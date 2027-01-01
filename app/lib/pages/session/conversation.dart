// 對話視圖：CLI 自己寫下的對話紀錄整理成的時間軸。對應 web/src/Conversation.tsx 的 Conversation、
// ChatItem、Steps、ToolRow、CommandGroup、ThinkingRow、Thought、TurnFooter（手機與滑鼠兩種排法）、WorkFoldRows、Clamp，
// 與 styles.css 的 .chat-scroll、.chat-list、.bubble、.chat-work、.steps、.step-row、.chat-turn（含 .is-touch）、
// .chat-notice、.chat-divider（手機的覆寫：左右留 12、上 46、下 52，項目之間 10）。
// 數字照網頁端量的（402 寬的手機，介面縮放 13/14，對話字號 14）；電腦才有的固定像素乘 desktopPx。
// 清單從底部排起（reverse），新內容進來時停在最新的地方；捲到頂端附近往前讀一段。CLI 停下了、紀錄還沒寫一輪結束時補上
// 最後一輪的收尾列（closeLastRound）。最下面接著輸入卡上方的工作小卡（work_dock.dart），空白處畫吉祥物的浮水印。
// 收尾列的「更多」（回到提问、查看改动、从这里分叉、回到这一轮之前，分叉與回退照 CLI 能不能做）與用量小框（turn_stats.dart）；
// 回到某一輪之前時 CLI 的動作選單從那一輪的「⋯」旁彈出（rewind_menu.dart）。
import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:http/http.dart' as http;
import 'package:markdown/markdown.dart' as md;

import 'package:flutter/foundation.dart' show TargetPlatform, ValueListenable, defaultTargetPlatform;
import 'package:material_ui/material_ui.dart' show SelectionArea, SelectionAreaState;
import 'package:flutter/rendering.dart'
    show
        BoxHitTestEntry,
        BoxHitTestResult,
        FlexParentData,
        RenderFlex,
        RenderParagraph,
        ScrollDirection,
        SelectionStatus;
import 'package:flutter/scheduler.dart' show SchedulerBinding, SchedulerPhase;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../api/api.dart' show ApiError;
import '../../api/models.dart' show BackgroundTask;
import '../../logic/agent_kinds.dart' show cliOf;
import '../../logic/away.dart' show AwaySummary, backgroundEnds;
import '../../logic/aside.dart' show cleanQuote;
import '../../logic/chat_find.dart';
import '../../logic/chat_image.dart' show ImageParts;
import '../../logic/export_chat.dart' show exportName, exportTurns;
import '../../logic/format.dart' show waitingFor;
import '../../logic/format.dart' as format show clock;
import '../../logic/chat_images.dart';
import '../../logic/chat_minimap.dart';
import '../../logic/composer.dart' show pillsOf, withoutRange;
import '../../logic/paths.dart' show hasPathSeparator, lastSeparatorIndex, pathSeparator;
import '../../logic/question_pin.dart' show pinGap, pinStick, pinStickMobile, pinText;
import '../../logic/steer.dart' show PendingSendKind, PendingSteer;
import '../../logic/session_weave.dart';
import '../../logic/steps.dart';
import '../../logic/subagents.dart';
import '../../logic/transcript.dart';
import '../../logic/view_prefs.dart' show columnInset;
import '../../logic/work_dock.dart';
import '../../logic/yarn.dart' show WeaveDyes;
import '../../logic/turn_rail.dart';
import '../../logic/turn_result.dart' show RoundOutcome, TestStatus, roundOutcome, testLabel;
import '../../logic/usage.dart' show formatUsd;
import '../../platform/photo_album.dart'
    show canShareImage, saveImageActionLabel, saveImageToAlbumOrDisk, savedImageActionLabel, shareImageBytes;
import '../../platform/platform.dart' show copyPng;
import '../../state/search_folding.dart';
import '../../state/transcript_feed.dart';
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/css_value.dart' show cssColorOf;
import '../../theme/theme.dart';
import '../../theme/theme_paint.dart' show ThemePaints;
import '../../ui/code_editor.dart' show CodeEditorState;
import '../../ui/context_menu.dart' show MenuEntry, contextMenuOpen, overlayRect, showContextMenu;
import '../../ui/code_tones.dart';
import '../../ui/controls.dart';
import '../../ui/float_portal.dart';
import '../../ui/icon.dart';
import '../../ui/image_viewer.dart';
import '../../ui/find.dart';
import '../../ui/jump_button.dart';
import '../../ui/key_focus.dart';
import '../../ui/markdown.dart'
    show
        FindText,
        MarkdownImageBuilder,
        MarkdownTableMemory,
        MarkdownTableScope,
        MarkdownView,
        markdownFindCount,
        parseMarkdown,
        previewPath;
import '../../ui/markdown_plugins.dart' show markdownPlugins;
import '../../ui/menu_focus.dart' show MenuFocus;
import '../../ui/weave/yarn_strip.dart';
import '../../ui/hover_reveal.dart';
import '../../ui/no_select_tap.dart';
import '../../ui/outset.dart';
import '../../ui/pet.dart' show PetPill, PetStage;
import '../../ui/pull_up.dart';
import '../../ui/quote.dart';
import '../../ui/scroll_anchor.dart' show ScrollAnchorBox, ScrollAnchorController, SliverScrollAnchor;
import '../../ui/scroll_selection.dart';
import '../../ui/seek_list.dart';
import '../../ui/shell_text.dart';
import '../../ui/smooth_wheel.dart';
import '../../ui/theme_part.dart';
import '../../ui/theme_surface.dart' show surfaceDecoration;
import '../../ui/title_tip.dart';
import '../../ui/toast.dart' show showToast;
import '../../ui/form.dart' show cssPx;
import '../../ui/ui_scale.dart';
import '../../ui/view_prefs.dart';
import 'away_card.dart';
import 'background_pill.dart';
import 'chat_images.dart';
import 'chat_minimap.dart';
import 'chat_search.dart';
import 'copy_sheet.dart' show showChatCopySheet;
import 'diff_view.dart' show DiffView;
import 'question_pin.dart';
import 'quote_bar.dart';
import 'share_card.dart' show RenderedImage, renderShareImage;
import 'share_image_menu.dart';
import 'turn_rail.dart';
import 'composer.dart' show agentName;
import 'subagent_state.dart';
import 'turn_outcome.dart';
import 'turn_stats.dart';
import 'turn_trace.dart';
import 'chat_pane.dart';
import 'work_dock.dart';

/// 一個畫面單位：一項，或一段收起來的過程（「工作了 X」那一列）。展開的過程只有那一列是這個單位，
/// 裡面每一項各自是一個單位（web/src/virtualList.ts 的 Unit）。
/// 要跳過去看的那一步（交付卡的測試記錄，網頁端 chatScroll 的 revealStep）：步驟組的 key、那一步的 key；[serial] 每次
/// 換一個值（同一步再點一次也跳）。step 是空的時只跳到那一項（「详情」的長條圖，網頁端的 revealItem）。
typedef StepTarget = ({String item, String step, int serial});

/// [StepTarget] 的 item 寫這個：捲到對話最下面。
const chatLatest = '\u0000latest';

typedef _Unit = ({String key, int start, int end, WorkFold? fold, bool open, ItemType? type, ChatInsert? insert});

/// 對話裡照時間插入的一項（團隊統籌會話頁的成員卡片、直接發給成員的訊息、團隊系統提示）：
/// 排在 [at] 之前最後一項的後面；落在一段過程（「工作了 X」那一組，收起或展開）裡的，排在那一段後面，不打開它。比對話最早
/// 的一項還早、前面還有更早的紀錄沒讀進來時先不放（讀到那裡再放），沒有更早的紀錄時放在最上面。[key] 要穩定（清單照它找回
/// 位置：卡片展開、打到一半的字跟著它走）。
class ChatInsert {
  const ChatInsert({
    required this.key,
    required this.at,
    required this.builder,
    this.showWhenEmpty = false,
    this.gap = 0,
  });

  final String key;

  /// 毫秒。
  final int at;
  final WidgetBuilder builder;

  /// 對話尚無任何逐字稿事件時是否仍於空狀態引導下方呈現（僅用於不依賴逐字稿的系統卡片，如記憶體保護）。
  final bool showWhenEmpty;

  /// 跟上一項的距離比一般的間距多多少（CSS 像素；負的是靠近，同一位接著說的下一則用）。
  final double gap;
}

/// 你的一則訊息怎麼畫（[Conversation.userItem]）：[text] 換掉泡泡裡的字、[above]／[below] 放在泡泡上面／下面（靠右），
/// [replace] 整個換掉泡泡。都是 null 時照常畫。泡泡上面靠右的位置在捲到畫面頂端時會被右上角的搜尋圓鈕蓋住，小標放下面。
typedef ChatUserView = ({String? text, Widget? above, Widget? below, Widget? replace});
typedef _CollapseTarget = ({String key, bool fold, String label});

class Conversation extends StatefulWidget {
  const Conversation({
    super.key,
    required this.feed,
    required this.agent,
    required this.live,
    required this.onMissing,
    this.reply,
    this.footer,
    this.next,
    this.running = true,
    this.pending = false,
    this.compacting = false,
    this.reconnecting,
    this.shells,
    this.teamPill,
    this.petStage,
    this.onQuote,
    this.onAside,
    this.onSubagent,
    this.search = true,
    this.away,
    this.share,
    this.header,
    this.onResult,
    this.onTurnChanges,
    this.stepTarget,
    this.waiting,
    this.workDockFloats = false,
    this.workDockPet,
    this.workDockDispatch,
    this.workDockCollapsed,
    this.onWorkDockCollapsedChanged,
    this.onFork,
    this.onRewind,
    this.rewindMenu,
    this.rewound,
    this.peek = false,
    this.pendingInserts = const [],
    this.lateInserts = const {},
    this.inserts = const [],
    this.insertsOnly = false,
    this.userItem,
    this.promptText,
    this.select,
    this.emptyText,
    this.elsewhere = false,
    this.onElsewhere,
    this.liveElsewhereLabel,
    this.onLiveElsewhere,
    this.livePillKey,
    this.workDockKey,
    this.onWorkDockShown,
    this.onOpenFileAt,
    this.onEditPrompt,
    this.pendingApprovalCount = 0,
    this.pendingApprovalLabel,
    this.compactLiveDock = false,
    this.onStopBackground,
    this.onStopShell,
    this.onInspectShell,
    this.linkPillShown = false,
    this.showTurnOutlinePill = true,
    this.turnOutlineTrigger,
    this.pendingInitialPrompt,
    this.startupConnecting = false,
    this.startupPrompt,
    this.startupTrusting = false,
    this.onStartupTerminal,
    this.onStartupTrust,
    this.weave,
    this.stepsOpen = true,
  });

  /// 工作中是否自動展開這一輪最新的一段步驟（對話頁與子代理、成員的過程頁預設皆開啟，共用同一套規則）。
  final bool stepsOpen;

  /// 织线開著時的染色：每輪工作多一條織成的帶子；null 是不織。
  final WeaveDyes? weave;

  /// 新建或剛喚醒會話的首條待送達使用者訊息：逐字稿尚未寫入首輪事件時立即在頂部呈現氣泡與啟動進度卡。
  final String? pendingInitialPrompt;

  /// 會話串流是否尚在建立連線（顯示「正在连接会话进程…」）。
  final bool startupConnecting;

  /// CLI 啟動階段正在等待使用者互動確認的類型（如 `'trust'`、`'hooks'`、`'choice'`）。
  final String? startupPrompt;

  /// 啟動確認卡上的「允许并继续」是否正在送出。
  final bool startupTrusting;

  /// 啟動確認卡上的「查看终端」回呼。
  final VoidCallback? onStartupTerminal;

  /// 啟動確認卡上的「允许并继续」回呼。
  final VoidCallback? onStartupTrust;

  /// 點擊帶行號的檔案連結時優先呼叫（缺省退回既有 [StepFiles.onPreview] 或 [reply] 處理）。
  final void Function(String path, int? line, int? endLine)? onOpenFileAt;

  /// 使用者氣泡點擊「编辑重发」時的回呼。
  final void Function(String text)? onEditPrompt;

  /// 目前待審批項總數（用於底部待處理膠囊顯示「· 还有 N 项」與離開摘要補報）。
  final int pendingApprovalCount;

  /// 底部待處理膠囊的具體摘要文案；未給時顯示「有待处理审批」。
  final String? pendingApprovalLabel;

  /// 行動端已將 `LivePill` 合併進 `WorkDock` 時設為 true，抑制底部重複懸浮的 `LivePill`。
  final bool compactLiveDock;

  /// 後台命令彈窗的「全部停止」、單項「停止」與「查看」回呼。
  final VoidCallback? onStopBackground;
  final void Function(String id)? onStopShell;
  final void Function(String id)? onInspectShell;

  /// 上層是否正在顯示斷線 `LinkPill`：為 true 時頂部收起條自動下移避讓。
  final bool linkPillShown;

  /// 行動端是否於對話頂角顯示輕量「輪次大綱」膠囊（頂欄已內建入口時可設為 false）。
  final bool showTurnOutlinePill;

  /// 外部（如頂欄按鈕）觸發打開行動端輪次大綱 BottomSheet 的訊號。
  final ValueListenable<int>? turnOutlineTrigger;

  /// 只呈現插入項目（如「团队动态」的「成员」分組）：不把統籌對話紀錄還有更早分頁當作空畫面，也不自動往前讀統籌對話紀錄。
  final bool insertsOnly;

  /// 團隊頁的分頁：「全部记录」找到的那一處在另一頁（[select] 沒挑它）時交出去，由會話頁換到那一頁再跳。沒給時有 [select]
  /// 就不搜「全部记录」。
  final ValueChanged<String>? onElsewhere;

  /// 團隊頁的分頁：CLI 正在做的那一輪在另一頁（[select] 沒挑它）。這一頁的對話清單最後一輪照已結束收尾，
  /// 共用的工作膠囊與目前命令小卡則照會話整體狀態繼續顯示。
  final bool elsewhere;

  /// 團隊頁共用工作膠囊：這一輪屬於另一個分頁時的簡短來源標示（如「团队动态」「对话」）；本分頁或一般會話為 null。
  final String? liveElsewhereLabel;

  /// 團隊頁共用工作膠囊：點擊後切換到這一輪所屬的分頁並定位至該輪；未給時回到目前分頁最新處。
  final VoidCallback? onLiveElsewhere;

  /// 團隊頁兩個分頁共用同一個 [LivePill] 與 [WorkDock] 實例時傳入的鍵，切換分頁時保留動畫與展開狀態不跳動。
  final Key? livePillKey;
  final Key? workDockKey;

  /// 工作小卡實際是否顯示（已扣除與末尾展開步驟重複的執行中命令）：供會話頁同步輸入卡圓角與寵物停駐位置。
  final ValueChanged<bool>? onWorkDockShown;

  /// 團隊頁的分頁（統籌頁分成「对话」與「团队动态」）：從紀錄的項目裡挑出這一頁要畫的（整輪整輪地挑）。給了時
  /// 輪次導覽只列讀進來的那幾輪（後端數的輪數與大綱是兩頁合起來的）；「全部记录」找到另一頁的內容時交給 [onElsewhere]。
  final List<Item> Function(List<Item> items)? select;

  /// 挑完沒有東西可畫時寫的說明（[select] 用）；沒給時照一般的「还没有对话」。
  final String? emptyText;

  /// 照時間插入對話的項目（見 [ChatInsert]；團隊頁的成員卡片）。
  final List<ChatInsert> inserts;

  /// 團隊頁：統籌收到的訊息前面 Tap-Code 接上的團隊說明、進展通知怎麼畫（見 [ChatUserView]）；回傳 null 照常畫。
  final ChatUserView? Function(UserItem item)? userItem;

  /// 團隊頁：輪次導覽寫的提問（統籌收到的訊息只寫你打的字或小標，不寫 Tap-Code 接上的原文）；沒給時照原文。帶著那一輪
  /// 提問的時間（毫秒，可能沒有）與後端標明的訊息來源（若有），用來對上同一則的通知事件或直接依來源渲染。
  final String Function(String text, int? at, {MessageOrigin? origin})? promptText;

  /// 送進 CLI、還沒出現在紀錄裡的待落地氣泡（CLI 空閒時直接送出與 ⚡ 插入当前回合，見 state/steer_watch.dart）：
  /// 畫在對話最後面（淡淡的），等你的卡片上面。
  final List<PendingSteer> pendingInserts;

  /// ⚡ 送出、但插入前這一輪就已結束，CLI 改成新的一輪送出的訊息（項目的 key；網頁端的 lateInserts）：底下註明一句。
  final Set<String> lateInserts;

  /// 最新一則回覆收尾列「更多」裡的「从这里分叉」（網頁端的 onFork）：CLI 只能從目前為止整段分叉，所以只放在最新的那一則；
  /// 對不上 CLI 的對話、CLI 接不回對話時是 null。開好新的會話才收起選單（期間那一項轉圈）。
  final Future<void> Function()? onFork;

  /// 收尾列「更多」裡的「回到这一轮之前」（CLI 的訊息清單，Claude Code 的 /rewind；網頁端的 onRewind）：給那一輪提問的 key
  /// 與收尾列的 key（CLI 的動作選單從那一列的「⋯」旁彈出，見 [rewindMenu]）。CLI 不能回退時是 null。
  final void Function(String prompt, String turn)? onRewind;

  /// 包住收尾列的「⋯」（收尾列的 key、按鈕）：回到這一輪之前時，CLI 的動作選單從它旁邊彈出（網頁端 SessionView 的
  /// rewindAnchor）。
  final Widget Function(String turn, Widget button)? rewindMenu;

  /// 回到某一輪之前（恢復了對話）先藏起來的那一段，從 [from] 到 [to]（含兩端；網頁端 SessionView 的 rewound）：CLI 要等
  /// 下一則提問才會在紀錄裡接出新的分支。
  final ({String from, String to})? rewound;

  /// 下半部露出小終端（`.stage.is-peek`）：工作膠囊那一列離對話區底邊 8。
  final bool peek;

  /// CLI 先停下來等子代理（狀態是 background）：還沒回來的子代理與 Workflow 幾個（網頁端的 `waiting`）。這一輪照樣算還在
  /// 進行（不補收尾列、過程不收起），工作中的膠囊寫「等 2 个子代理回来」。
  final ({int? agents, int? workflows})? waiting;

  /// 輸入卡上方的工作小卡（work_dock.dart）浮成一張完整的卡：下面不是輸入卡（對話與終端上下分開、輸入卡上面有提示）。
  /// 子代理的過程這類下面什麼都沒有的，照接在輸入卡上的樣子畫在最下面。
  final bool workDockFloats;

  /// 像素寵物蹲在工作小卡上時跟著的位置（會話畫面給）；不蹲在小卡上時是 null。
  final LayerLink? workDockPet;

  /// 下方「派出去的任务／顺便问／子代理」的計數摘要，於工作小卡收合為單行時合併顯示。
  final WorkDockDispatchSummary? workDockDispatch;

  /// 工作小卡的單行收合狀態（由會話頁維護，統籌兩分頁共用）；省略時依裝置寬度預設。
  final bool? workDockCollapsed;

  /// 工作小卡切換收合／展開為單行時的回呼。
  final ValueChanged<bool>? onWorkDockCollapsedChanged;

  /// 跳到某一組步驟裡的某一步：展開它所在的過程、步驟組與命令組，那一步展開看輸出，再捲過去標示一下。
  final ValueNotifier<StepTarget?>? stepTarget;

  /// 收尾列的「交付」、成果摘要：打開那一輪（提問的 key）的交付卡（右側欄）；沒給時先提示。
  final ValueChanged<String>? onResult;

  /// 成果摘要的「改动」：在右側欄看那一輪的改動；沒給時先提示。
  final ValueChanged<String>? onTurnChanges;

  /// 對話上方置頂的一行（網頁端 Conversation 的 header：目標，見 goal.dart）：在搜尋列下面、對話區上面。
  final Widget? header;

  /// 收尾列的「复制为图片」（標題列的資料、設定記在哪裡、怎麼放進剪貼簿）。網頁端沒有 shareMeta 時沒有這顆按鈕（子代理的
  /// 過程，那裡的紀錄不寫一輪結束、沒有收尾列）；這裡沒給時按鈕照舊提示還沒有。
  final ShareSetup? share;

  /// 點子代理卡片的「查看过程」（subagent_preview.dart 的 openSubagent）；沒給時先提示。
  final ValueChanged<Subagent>? onSubagent;

  /// 回到會話時對話上方的「离开 25 分钟：…」（session_screen.dart 照這台裝置上次看到它的時刻算）；沒有時是 null。
  final ({AwaySummary summary, AwayState state, VoidCallback onClose})? away;

  /// 對話內搜尋（右上角的圓鈕、⌘F／Ctrl+F）；子代理的過程裡不放（網頁端藏起圓鈕：會蓋住第一則提示）。
  final bool search;

  /// 輸入卡上的像素寵物推工作膠囊時跟它聯絡（膠囊在哪、推到哪、打碎時藏起來）。
  final PetStage? petStage;

  final TranscriptSource feed;
  final String agent;

  /// 會話還在跑；CLI 在等你回應（這時不顯示工作中膠囊）；正在壓縮上下文（顯示壓縮中動態膠囊）。
  final bool running;
  final bool pending;
  final bool compacting;

  /// CLI 正在重新連線模型服務時膠囊上的字（logic/format.dart 的 retryText），優先於其他字樣。
  final String? reconnecting;

  /// 做完了、只剩後台命令在跑（開發伺服器之類）：工作膠囊的位置換成「后台在跑」（background_pill.dart），點開列出是哪些。
  final List<BackgroundTask>? shells;

  /// 統籌頁：統籌這一輪停下、團隊還有事在進行時，工作膠囊的位置換成團隊工作膠囊（team_pill.dart），優先於「后台在跑」。
  /// 給的是膠囊最寬多少時怎麼畫；統籌工作中、團隊沒有活動、不是統籌頁時是 null。
  final Widget Function(double maxWidth)? teamPill;

  /// CLI 正在工作（網頁端的 `working`）。這一輪還在不在進行（最後一輪的過程不收起、還沒結果的工具轉圈、最新的一組命令
  /// 展開）另外看會話在不在跑、紀錄裡有沒有還沒結果的工具、是不是在等你（見 [_ConversationState._live]）。
  final bool live;
  final ValueChanged<String> onMissing;

  /// 畫回覆（Markdown）；沒給時照原文畫。
  final Widget Function(String text, MarkdownImageBuilder? image)? reply;

  /// 選字的「引用」：放進輸入卡（會話結束了沒有輸入卡，是 null）；「顺便问」：從這段對話分叉出去問（對不上 CLI 的
  /// 對話時是 null）。兩個都是 null 時選字不浮出工具列。
  final void Function(String text, bool code)? onQuote;
  final void Function(String text, bool code)? onAside;

  /// 對話最後的「在等你」卡片（`.chat-approval`，跟上面隔 14）。
  final Widget? footer;

  /// 剛處理完這個會話的批准，還有別的會話在等你：對話最後寫一行「下一个待处理：<会话标题>」，點了切過去。
  final ({String title, VoidCallback open})? next;

  @override
  State<Conversation> createState() => _ConversationState();
}

/// 清單裡的元件自己捲動畫面、把自己留在原處（等你的卡片展開「拒绝并说明」的說明欄）：用 [hold] 包住那一下捲動，不算往上
/// 翻閱，不出現「回到最新」（網頁端那張卡片在清單外面，展開時沒有捲動事件）。之後你自己捲了才照位置算。
class ChatScrollHold extends InheritedWidget {
  const ChatScrollHold({super.key, required this.hold, required super.child});

  final void Function(VoidCallback scroll) hold;

  /// 外面的對話視圖；不在對話視圖裡時是 null（照常捲）。
  static void Function(VoidCallback scroll)? of(BuildContext context) =>
      context.getInheritedWidgetOfExactType<ChatScrollHold>()?.hold;

  @override
  bool updateShouldNotify(ChatScrollHold old) => false;
}

class _ChatScrollController extends ScrollController {
  @override
  ScrollPosition createScrollPosition(ScrollPhysics physics, ScrollContext context, ScrollPosition? oldPosition) =>
      _ChatScrollPosition(
        physics: physics,
        context: context,
        initialPixels: initialScrollOffset,
        oldPosition: oldPosition,
      );

  /// 排版期 `SliverScrollAnchor` 以 `correctBy` 補完捲動位置後呼叫一次，通知讀屏樹與既有的捲動監聽器同步位置。
  void notifyAfterCorrection() {
    for (final position in positions) {
      if (position is _ChatScrollPosition) position.notifyAfterCorrection();
    }
  }
}

class _ChatScrollPosition extends ScrollPositionWithSingleContext {
  _ChatScrollPosition({required super.physics, required super.context, super.initialPixels, super.oldPosition});

  void notifyAfterCorrection() => notifyListeners();
}

class _ConversationState extends State<Conversation> {
  final _scroll = _ChatScrollController();

  /// 對話清單整塊的焦點（自己不拿焦點，只看裡面有沒有焦點、列出裡面的按鈕；見 [_ChatTraversal]）。
  final _listFocus = FocusNode(debugLabel: '对话清单', canRequestFocus: false, skipTraversal: true);

  /// 正在為了鍵盤焦點捲動清單（捲完、建出新的項目之後才放焦點）。
  var _revealing = false;

  /// 展開的過程（「工作了 X」）、步驟（沒點過的照預設：工作中這一輪最新的一段自動展開）、長訊息、工具步驟（與它展開後的
  /// 長結果，key 是 `<步驟>:r`）、命令組（點過的照你點的，沒記的照預設：工作中最新的一組展開）。
  final _openFolds = <String>{};
  final _steps = <String, bool>{};
  final _showAllSteps = <String>{};
  String? _suppressedStepsRound;
  String? _suppressedStepsAnchor;
  OngoingStepsRound _ongoingSteps = (roundKey: null, roundStart: 0, activeStepsIndex: -1);
  var _autoStepsSuppressed = false;
  String? _autoOpenStepsKey;
  final _clamps = <String>{};
  final _tools = <String>{};
  final _groups = <String, bool>{};
  FoldState? _folds;

  /// 這一次畫的時間軸項目（算間距時看收尾列有沒有成果摘要）。
  List<Item> _items = const [];

  /// 最新一則回覆的收尾列（網頁端的 latestTurn）與清單裡第一個收尾列（網頁端的 firstTurn）。
  String? _latestTurn;
  String? _firstTurn;

  /// 子代理，照開它的工具呼叫的 ID；最後一個收尾列在第幾項（見 build）。
  Map<String, Subagent> _agents = const {};
  var _lastTurn = -1;

  /// 每一輪的成果（改了幾個檔案、測試結論）：收尾列出現時這一輪已經做完，依收尾列快取（網頁端的 outcomeCache）。
  /// 背景跑的測試要看結束通知（可能隔了幾輪才到），所以連同那時對上了幾則結束通知一起記，對上的變多時重算。
  final _outcomes = Expando<(int, RoundOutcome)>();

  /// 整段對話裡背景命令的結束（backgroundEnds）：照這一次畫的清單，最多算一次。
  List<Item>? _endsFor;
  Map<String, bool> _ends = const {};

  /// 這個 CLI 的任務清單只在一輪裡有效（工作小卡照它決定沒走完的清單要不要收起，見 workDockOf）。
  bool get _turnTasks => cliOf(widget.agent)?.turnTasks ?? false;

  RoundOutcome? _outcome(List<Item> items, int index) {
    final item = items[index];
    if (item is! TurnItem || item.prompt == null) return null;
    if (!identical(items, _endsFor)) {
      _endsFor = items;
      _ends = backgroundEnds(items);
    }
    final ends = _ends;
    final cached = _outcomes[item];
    if (cached != null && cached.$1 == ends.length) return cached.$2;
    final outcome = roundOutcome(items, index, item.prompt!, ends: ends);
    _outcomes[item] = (ends.length, outcome);
    return outcome;
  }

  /// 有成果摘要的收尾列（改了檔案或跑過測試）：整組不往上縮（`.chat-turn-group`）。
  /// 這一次畫的單位照 key 找位置（findChildIndexCallback 用）。
  final _indexOf = <String, int>{};

  // ── 對話內搜尋（web/src/ChatSearch.tsx）：打字不搜，送出後從資料數符合處（清單只畫畫面附近的單位），
  // 跳到還沒畫出來的那一處時先往那邊捲，畫好再捲到它。 ──
  var _findOpen = false;
  final _findInput = TextEditingController();
  final _findFocus = FocusNode(debugLabel: 'chat-find');

  /// 送出的字與它正規化後的樣子；空的是沒在搜。
  var _sent = '';
  var _query = '';

  /// 符合處，從最早到最新（每次畫的時候照現在的內容算）。
  List<FindHit> _hits = const [];

  /// 目前這一處（哪一段字的第幾處）與它在 [_hits] 的位置；送出後找到最近的一處前是 null。
  ({String block, int nth})? _current;
  var _currentAt = 0;
  final _target = FindTarget();

  /// Markdown 的符合處要照畫的方式數：照關鍵字與內容快取。
  final _markdownHits = <(String, String), int>{};

  /// 送出後，畫好時要找最近的一處、捲過去。
  var _seek = false;

  /// 捲動中：搜尋圓鈕淡出。[_wantScrolling] 記錄最新狀態，避免延後寫入期間讀到舊值而逐格切換或卡住。
  final _scrolling = ValueNotifier(false);
  var _wantScrolling = false;
  var _scrollingQueued = false;

  /// 捲動進行中（含離散滾輪與慣性尾段，靜止 90ms 後歸零）：非毛玻璃主題於捲動期間略過浮動按鈕高斯模糊。
  final _inMotion = ValueNotifier(false);
  var _wantMotion = false;
  var _motionQueued = false;
  Timer? _motionIdle;

  /// 停下來讀了一會兒。手機上有一句停在頁頂時，搜尋鈕與輪次膠囊在它下面，正好壓著正文的前兩行：停下 2.5 秒後淡出，
  /// 手指一動、停下就再出現。
  final _resting = ValueNotifier(false);
  Timer? _rest;

  void _restSoon() {
    _rest?.cancel();
    _resting.value = false;
    _rest = Timer(const Duration(milliseconds: 2500), () => _resting.value = true);
  }

  /// 剛有一句停在頁頂：從這時起算。
  var _pinHeld = false;
  void _pinMoved() {
    final held = _pinBottom.value > 0;
    if (held && !_pinHeld) _restSoon();
    _pinHeld = held;
  }

  /// 手機頁頂浮著的按鈕現在讓開嗎。
  bool _aside(bool mobile) => _scrolling.value || (mobile && _resting.value && _pinBottom.value > 0);

  /// 畫面上的單位（key → 元件），找看得到的範圍與捲過去時用。
  final _shown = <String, BuildContext>{};
  final _openStepHeads = <String, BuildContext>{};
  final _parentFold = <String, WorkFold>{};
  final _collapseTarget = ValueNotifier<_CollapseTarget?>(null);
  final _waitingOffscreen = ValueNotifier<bool>(false);
  bool? _reportedDockShown;
  var _dockDedupActive = false;
  List<_Unit> _units = const [];

  // ── 選字工具列（web/src/QuoteBar.tsx）：清單外包一層選取容器，照它的選取範圍算工具列的位置；選好了（放開滑鼠、
  // 放開選取把手）才出現，選的時候先藏起來，捲動時跟著走、捲出對話區就先藏起來。 ──
  final _quoteDelegate = ScrollSelectionDelegate();

  /// 回覆裡的表格現在怎麼排、在看表格還是圖表（捲出畫面再回來不重設）。
  final _tables = MarkdownTableMemory();
  final _quoteKey = GlobalKey(debugLabel: 'chat-quote');
  final _paneKey = GlobalKey(debugLabel: 'chat-pane');
  final _selectionArea = GlobalKey<SelectionAreaState>();

  /// 選字區的焦點：點了才拿（選字的快捷鍵），不在 Tab 的順序裡（網頁端對話區不是 Tab 停得到的地方，不然 Tab 多停一次、看不到停在哪）。
  final _selectionFocus = FocusNode(debugLabel: '对话选字', skipTraversal: true);
  final _quoteCode = QuoteCodeRegistry();

  /// 選到的字（整段在程式碼裡時 [code]）與工具列的位置；沒有選字、或選取範圍不在畫面上時是 null。
  ({String text, bool code, QuotePlace place})? _quote;

  /// 選字還沒選好（拖動中）。
  var _selecting = false;

  // ── 跳轉點（web/src/TurnRail.tsx）：你的每一則訊息一輪；照畫面上的位置算讀到哪一輪，點了跳過去並閃一下。 ──
  final _rail = RailModel();
  List<RailPrompt> _prompts = const [];
  var _readingIndex = ReadingIndex(const []);
  var _railDirty = true;
  var _reading = 0;
  var _readingQueued = false;

  // ── 右緣的縮影（logic/chat_minimap.dart、chat_minimap.dart）與停在頁頂的那一句（question_pin.dart）。 ──
  /// 清單每一列多高（量過的、估的）：縮影照它畫，跳到很遠的一項照它直接接著排。
  final _rows = ChatRows();
  final _shapes = MiniShapes();
  final _seekList = SeekListController();

  /// 縮影照著重畫的內容版本（[ChatRows.version]；排版中量到新的高度時，畫完再通知）。
  final _rowsSeen = ValueNotifier(0);
  late final _minimap = MinimapSource(
    rows: _rows,
    changed: _rowsSeen,
    scroll: _scroll,
    anchor: _anchor,
    model: _rail,
    onSeek: _seekSpot,
    onAsk: _jumpTo,
    onReach: _reach,
  );

  /// 停在頁頂的那一句的下緣（沒有停著是 0）：頁頂浮著的按鈕照它往下讓。
  final _pinBottom = ValueNotifier(0.0);
  PinTurns _pinTurns = PinTurns(turns: const [], units: const {}, ask: (_) => false);

  /// [_pinTurns] 的每一輪是哪一項。
  List<Item> _pinItems = const [];

  /// 跳過去的那一則（閃一下的時刻）。
  ({String key, int at})? _flash;

  /// 「跳到某一轮」那一頁開著時是它的 context（跳過去時收起來）。
  BuildContext? _railPage;

  /// 點了還沒讀進來的那一輪（整段對話的第幾輪）：往前讀了幾次、什麼時候點的（見 [_reach]）。
  ({int round, int requests, int at})? _reaching;

  /// 每一項在第幾個單位（收起來的過程裡的項目算那一列）：「全部记录」的結果照它找到那一項。
  final _unitOfItem = <String, int>{};

  // 「全部记录」（會話綁定的那一份對話，後端的搜尋索引）：送出後列出每一處，點了才往前讀到那裡、捲過去。
  var _all = false;
  RemoteFound? _found;
  int? _selected;
  int? _locatingAt;
  String? _lost;
  ({RemoteHit hit, int tries})? _locating;
  var _request = 0;

  /// 有「全部记录」可以選：資料來源搜得到後端的索引，而且已經對上 CLI 的紀錄。
  TranscriptSearch? get _remote {
    final feed = widget.feed;
    if (widget.select != null && widget.onElsewhere == null) return null;
    return feed is TranscriptSearch && (feed as TranscriptSearch).conversation != null
        ? feed as TranscriptSearch
        : null;
  }

  final _listKey = GlobalKey(debugLabel: 'chat-list');

  @override
  void initState() {
    super.initState();
    widget.feed.addListener(_changed);
    _scroll.addListener(_nearTop);
    _pinBottom.addListener(_pinMoved);
    HardwareKeyboard.instance.addHandler(_shortcut);
    _quoteDelegate.addListener(_selectionMoved);
    searchFolding.addListener(_foldingChanged);
    widget.stepTarget?.addListener(_revealStep);
    widget.turnOutlineTrigger?.addListener(_openRail);
    // 剛從終端切回對話：對話視圖這時才建起來，要看的那一步已經給了。
    if (widget.stepTarget?.value != null) WidgetsBinding.instance.addPostFrameCallback((_) => _revealStep());
  }

  // ── 跳到某一步（web/src/Conversation.tsx 的 STEP_EVENT）：含有它的過程、步驟組、命令組展開，它自己展開看輸出；展開的
  // 狀態照樣記著，之後收起來不會又被打開。 ──
  final _stepKey = GlobalKey(debugLabel: 'chat-step');

  /// 標示的那一步與標示的時刻。
  ({String step, int at})? _stepMark;
  var _stepSeeking = 0;

  void _revealStep() {
    final target = widget.stepTarget?.value;
    if (!mounted || target == null) return;
    // 捲到最新（團隊模式「N 待处理」：待處理那一疊在對話最下面）。
    if (target.item == chatLatest) {
      widget.stepTarget?.value = null;
      _toLatest();
      return;
    }
    // 只給了那一項（「详情」的長條圖跳到某一輪）：照跳轉點的做法捲過去、閃一下。
    if (target.step.isEmpty) {
      widget.stepTarget?.value = null;
      _jumpTo(target.item);
      return;
    }
    final items = widget.feed.timeline.items;
    final index = items.indexWhere((entry) => entry.key == target.item);
    if (index < 0) return;
    _stepSeeking = target.serial;
    // 收下了就清掉：之後從終端切回對話不會再跳一次。
    widget.stepTarget?.value = null;
    final item = items[index];
    setState(() {
      for (final fold in _folds?.folds ?? const <WorkFold>[]) {
        if (index >= fold.start && index < fold.end) _openFolds.add(fold.key);
      }
      _steps[target.item] = true;
      if (item is StepsItem) {
        for (final entry in groupCommands(item.steps)) {
          if (entry is CommandGroup && entry.steps.any((step) => step.key == target.step)) _groups[entry.key] = true;
        }
      }
      _tools.add(target.step);
      _stepMark = (step: target.step, at: DateTime.now().millisecondsSinceEpoch);
    });
    _seekStep(target, 0);
  }

  /// 那一步畫出來了就捲過去（上面留一點位置）；它那一組還沒畫出來時先請清單捲到那一組。
  void _seekStep(StepTarget target, int tries) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _stepSeeking != target.serial) return;
      final shown = _stepKey.currentContext;
      if (shown != null) {
        Scrollable.ensureVisible(shown, alignment: 0.1, duration: const Duration(milliseconds: 260), curve: tapEase);
        return;
      }
      if (tries % 10 == 0) {
        final unit = _unitOfItem[target.item];
        if (unit != null) _reveal(unit, 0, whole: true, key: target.item);
      }
      if (tries < 90) _seekStep(target, tries + 1);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// 簡繁對照載好了（網頁端 ChatSearch 訂閱 searchFolding）：送出的關鍵字照它重新正規化，從資料重數、找最近的一處。
  void _foldingChanged() {
    if (!mounted || _sent.isEmpty) return;
    setState(() {
      _query = foldText(_sent);
      _markdownHits.clear();
      _seek = !_all;
    });
  }

  @override
  void didUpdateWidget(Conversation old) {
    super.didUpdateWidget(old);
    if (old.feed != widget.feed) {
      old.feed.removeListener(_changed);
      widget.feed.addListener(_changed);
      _olderAuto = 0;
      _olderStuck = false;
      _olderFailed = false;
    }
    if (old.stepTarget != widget.stepTarget) {
      old.stepTarget?.removeListener(_revealStep);
      widget.stepTarget?.addListener(_revealStep);
    }
    if (old.turnOutlineTrigger != widget.turnOutlineTrigger) {
      old.turnOutlineTrigger?.removeListener(_openRail);
      widget.turnOutlineTrigger?.addListener(_openRail);
    }
    if (old.petStage != widget.petStage) {
      old.petStage?.setJumpShown(this, false);
      widget.petStage?.setJumpShown(this, !_roomEmpty && _away.value.away);
    }
    if (widget.footer == null && _waitingOffscreen.value) {
      _waitingOffscreen.value = false;
    }
  }

  @override
  void dispose() {
    widget.petStage?.setJumpShown(this, false);
    widget.feed.removeListener(_changed);
    widget.stepTarget?.removeListener(_revealStep);
    widget.turnOutlineTrigger?.removeListener(_openRail);
    searchFolding.removeListener(_foldingChanged);
    HardwareKeyboard.instance.removeHandler(_shortcut);
    _quoteDelegate
      ..removeListener(_selectionMoved)
      ..dispose();
    _rail.dispose();
    _hoverTurn.dispose();
    _anchor.clear();
    _selectionFocus.dispose();
    _scroll.dispose();
    _listFocus.dispose();
    _rest?.cancel();
    _motionIdle?.cancel();
    _resting.dispose();
    _scrolling.dispose();
    _inMotion.dispose();
    _collapseTarget.dispose();
    _rowsSeen.dispose();
    _pinBottom.dispose();
    _waitingOffscreen.dispose();
    _away.dispose();
    _findInput.dispose();
    _findFocus.dispose();
    super.dispose();
  }

  /// 畫好之後（或捲動時）算一次讀到哪一輪；同一格裡多次只算一次。
  void _queueReading() {
    if (_readingQueued) return;
    _readingQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _readingQueued = false;
      if (mounted) _measureReading();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// 讀到哪一輪（網頁端 useReading）：最後一則頂端在閱讀線（畫面頂端往下 96，矮的畫面是三成）以上的提問；在最下面
  /// 時是最後一輪。沒畫出來的提問照順序推：比畫面上最早的那一項還早的都在上面。
  void _measureReading() {
    _rowsSeen.value = _rows.version;
    final prompts = _prompts;
    var reading = prompts.isEmpty ? 0 : prompts.length - 1;
    final view = _viewport();
    final trackReading = prompts.length > 1 && _scroll.hasClients && _scroll.position.pixels > 4;
    final trackCollapse = _parentFold.isNotEmpty || _openStepHeads.isNotEmpty;
    _CollapseTarget? target;
    // 停在頁頂的那一句底下的內容看不到，從它的下緣算起。
    final edge = _pinBottom.value;
    if ((trackReading || trackCollapse) && view != null) {
      final shown = <int, double?>{};
      _Unit? first;
      for (final MapEntry(:key, value: context) in _shown.entries) {
        final index = _indexOf[key];
        if (index == null) continue;
        final rect = _inList(context.findRenderObject());
        if (rect == null) continue;
        if (trackReading) shown[index] = rect.top;
        final unit = _units[index];
        if (trackCollapse &&
            unit.fold == null &&
            unit.insert == null &&
            rect.bottom > view.top + edge &&
            rect.top < view.bottom &&
            (first == null || unit.start < first.start)) {
          first = unit;
        }
      }
      if (first != null && trackCollapse) target = _collapseAt(first, view.top + edge);
      if (trackReading) {
        final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
        final line = view.top + math.min(railReadingLine * px, view.height * 0.3);
        reading = _readingIndex.at(shown, line);
      }
    }
    _collapseTarget.value = target;
    final waitingOff =
        widget.footer != null &&
        view != null &&
        _scroll.hasClients &&
        _scroll.position.pixels > 8 &&
        switch (_inList(_footerKey.currentContext?.findRenderObject())) {
          final rect? => rect.top >= view.bottom - 8,
          null => true,
        };
    if (_waitingOffscreen.value != waitingOff) _waitingOffscreen.value = waitingOff;
    if (_reading != reading || _railDirty) {
      _reading = reading;
      _railDirty = false;
      _syncRail();
    }
  }

  _CollapseTarget? _collapseAt(_Unit unit, double top) {
    final fold = _parentFold[unit.key];
    if (fold != null) {
      final head = _inList(_shown[fold.key]?.findRenderObject());
      if (head != null && head.bottom > top) return null;
      return (key: fold.key, fold: true, label: (fold.ms ?? 0) >= 1000 ? '工作了 ${duration(fold.ms!)}' : '工作过程');
    }
    final head = _inList(_openStepHeads[unit.key]?.findRenderObject());
    if (head == null || head.bottom > top) return null;
    final steps = _items[unit.start] as StepsItem;
    return (key: unit.key, fold: false, label: '${steps.steps.whereType<ToolStep>().length} 个步骤');
  }

  double _topInset(BuildContext context, double width) {
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final mobile = UiScale.mobileOf(context);
    final touch = UiScale.touchOf(context);
    final topButton = widget.search && !_findOpen && _items.isNotEmpty;
    final clearTop = topButton && (mobile || touch || _narrow(context, width));
    // 跳轉點：右上搜尋圓鈕會與對話欄重疊時頂距讓開 46px，否則頂端停在畫面頂端往下 12。
    return (clearTop ? 46 : 12) * px;
  }

  /// 停在頁頂的那一行離頁頂多遠、大約多高（一行字加泡泡的內距）、跟下一句至少隔多遠：頂端有浮著的
  /// 按鈕時跳到某一句會停在它們下面，前一句要整個推出去，不能露出一截。
  double _pinStick(BuildContext context) => (UiScale.mobileOf(context) ? pinStickMobile : pinStick) * _cssPx;
  double _pinHeight(BuildContext context) =>
      MediaQuery.textScalerOf(context).scale(ChatText.sizeOf(context)) * _bubbleLine + _bubblePadding(context).vertical;
  double _pinGap(BuildContext context, double width) => math.max(pinGap * _cssPx, _topInset(context, width));

  /// 跳到第 [unit] 個單位時停在頁頂往下多少：它自己是一輪的開頭時照 [_topInset]，不然停在那一輪的那一句下面。
  double _topInsetOf(BuildContext context, double width, int unit) {
    final inset = _topInset(context, width);
    final turn = readingAt(_pinTurns.turns, unit);
    final turns = _pinTurns.turns;
    final pinned = turns.isEmpty || turns[turn] > unit ? _pinTurns.earlier : turns[turn] != unit && _pinTurns.ask(turn);
    return pinned ? math.max(inset, _pinStick(context) + _pinHeight(context) + 8 * _cssPx) : inset;
  }

  void _collapseAtTop(_CollapseTarget target, {bool all = false}) {
    final view = _viewport();
    if ((!all || target.fold) && view != null && _scroll.hasClients) {
      final topInset = _topInsetOf(context, view.width, _indexOf[target.key] ?? 0);
      _anchor.pinTag(target.key, desiredTop: view.top + topInset, index: () => _sliverIndexOf(target.key));
    }
    setState(() {
      if (all) {
        _openFolds.clear();
      } else if (target.fold) {
        _openFolds.remove(target.key);
      } else {
        final at = _indexOf[target.key];
        final unitStart = at != null && at < _units.length ? _units[at].start : -1;
        final inOngoingRound = _ongoingSteps.roundKey != null && unitStart >= _ongoingSteps.roundStart;
        _setStepOpen(target.key, false, inOngoingRound: inOngoingRound);
      }
    });
    _collapseTarget.value = null;
    if (!all || target.fold) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _reveal(0, 0, top: true, instant: true, key: target.key));
    }
  }

  /// 頁面的底是一個顏色時傳回它（停著的那一句背後用它往下淡出）；主題包寫成漸層、圖檔或半透明時是 null。
  Color? _pageColor(BuildContext context) {
    final color = TapTheme.colorsOf(context).sessionBg;
    return ThemePaints.of(context).session == null && color.a == 1 ? color : null;
  }

  /// 讀進來的那一段之前還有幾輪沒讀進來（後端數的；都讀進來了是 0）。
  int get _railBefore => widget.feed.more ? math.max(0, _earlier ?? 0) : 0;

  /// 後端數的、讀進來的那一段之前的輪數；只畫挑出來的幾輪時（[Conversation.select]）不算：那是兩頁合起來的數。
  int? get _earlier {
    final feed = widget.feed;
    if (widget.select != null || feed is! TranscriptRounds) return null;
    return (feed as TranscriptRounds).roundsBefore;
  }

  /// 跳轉點的大綱（只畫挑出來的幾輪時不用，同上）。
  TranscriptOutline? get _outline {
    final feed = widget.feed;
    return widget.select == null && feed is TranscriptOutline ? feed as TranscriptOutline : null;
  }

  /// 跳轉點的資料換成現在的（清單那一頁跟著重畫）：清單前面接上大綱裡還沒讀進來的那幾輪（網頁端 withOutline）。
  void _syncRail() {
    final feed = widget.feed;
    final outline = _outline;
    final before = _railBefore;
    final promptText = widget.promptText;
    var rows = withOutline(_prompts, outline?.outline, before);
    if (promptText != null) {
      rows = [
        for (final row in rows)
          RailPrompt(
            key: row.key,
            text: promptText(row.text, row.at, origin: row.origin),
            at: row.at,
            pending: row.pending,
            origin: row.origin,
            inserts: [
              // 沒有 origin 的插入列維持原文（與舊行為一致，也不對統籌事件清單做無快取掃描）；
              // 僅在後端已標明來源時依 origin 格式化小標或前言正文。
              for (final sub in row.inserts)
                sub.origin == null
                    ? sub
                    : (
                        key: sub.key,
                        text: promptText(sub.text, sub.at, origin: sub.origin),
                        at: sub.at,
                        origin: sub.origin,
                      ),
            ],
          ),
      ];
    }
    final lead = rows.length - _prompts.length;
    _rail.update(
      prompts: rows,
      lead: lead,
      earlier: _earlier,
      more: feed.more,
      older: feed.older,
      // 清單要更早的：大綱還沒列到最前面就多列大綱，列完了才往前讀對話（讀對話很重，長對話一輪就是好幾 MB）。
      outlining: outline?.moreOutline != null && before - lead > 0,
      outlineLoading: outline?.outlineLoading ?? false,
      reading: _reading + lead,
      reaching: _reaching?.round,
    );
  }

  /// 打開行動端可拖拽半屏／全屏「轮次大纲」BottomSheet。
  void _openRail() {
    if (!mounted || _prompts.isEmpty) return;
    showTurnOutlineSheet(
      context,
      model: _rail,
      onJump: _jumpRow,
      onJumpTo: _jumpTo,
      onOlder: _listOlder,
      detail: _railDetail,
      outlineInfo: _turnOutlineInfo,
      onContext: (ctx) => _railPage = ctx,
    ).whenComplete(() => _railPage = null);
  }

  /// 計算行動端輪次大綱每輪附加摘要（復用 `railDetail`，補齊測試結論、改動檔案數與報錯標記）。
  TurnOutlineInfo? _turnOutlineInfo(String key) {
    final items = _items;
    final start = items.indexWhere((item) => item.key == key);
    if (start < 0) return null;
    final detail = railDetail(items, key, live: _live(widget.feed.timeline));
    var hasError = false;
    int? turnIndex;
    for (var i = start + 1; i < items.length; i++) {
      final item = items[i];
      if (item is CommandItem) break;
      if (item is UserItem && !insertedAt(items, i)) break;
      if (item is ErrorItem) {
        hasError = true;
      } else if (item is StepsItem) {
        for (final step in item.steps) {
          if (step is ToolStep && step.result != null && !step.result!.ok) {
            hasError = true;
            break;
          }
        }
      } else if (item is TurnItem) {
        turnIndex = i;
      }
    }
    final outcome = turnIndex == null ? null : _outcome(items, turnIndex);
    return (detail: detail, tests: outcome?.tests ?? TestStatus.none, hasError: hasError, files: outcome?.files ?? 0);
  }

  /// 統計離開期間發生的報錯與失敗步驟數，供 `AwayCard` 補報。
  int _awayErrorCount(int since) {
    var count = 0;
    for (final item in _items) {
      if (item is ErrorItem && (item.at == null || item.at! > since)) {
        count++;
      } else if (item is StepsItem) {
        for (final step in item.steps) {
          if (step is ToolStep && step.at != null && step.at! > since && step.result != null && !step.result!.ok) {
            count++;
          }
        }
      }
    }
    return count;
  }

  /// 跳到清單的第幾列：大綱裡還沒讀進來的那幾列先往前讀到它，讀進來的直接跳。
  void _jumpRow(int index) {
    final lead = _rail.lead;
    if (index < lead) return _reach(_rail.base + index);
    _jumpLoaded(index - lead);
  }

  /// 跳到讀進來的第幾輪。
  void _jumpLoaded(int index) {
    if (index >= 0 && index < _prompts.length) _jumpTo(_prompts[index].key);
  }

  /// 點了還沒讀進來的那一輪（整段對話的第幾輪）：往前讀到它讀進來為止（一次讀的量有上限，不夠時再讀），再跳過去；
  /// 那一列轉圈（網頁端 TurnRail 的 reach）。對話正在往前讀時先記下來，讀完那一段接著讀。
  void _reach(int round) {
    final feed = widget.feed;
    final before = _railBefore;
    if (round >= before) return _jumpLoaded(round - before);
    if (feed is! TranscriptRounds) return;
    _reaching = (round: round, requests: feed.older ? 0 : 1, at: DateTime.now().millisecondsSinceEpoch);
    _syncRail();
    if (!feed.older) (feed as TranscriptRounds).loadOlderPrompts(before - round);
  }

  /// 往前讀完一段之後：讀到了就跳過去；讀不到那麼前面（後端數的和讀到的對不上、讀了好幾次）給出輕量提示後停在目前最早一輪；
  /// 超時則提示稍後再試。
  void _stepReach() {
    final target = _reaching;
    final feed = widget.feed;
    if (!mounted || target == null || feed.older) return;
    if (DateTime.now().millisecondsSinceEpoch - target.at > railReachTimeout.inMilliseconds) {
      _reaching = null;
      _syncRail();
      showToast(context, '加载较早轮次超时，请稍后再试', close: '关闭提示');
      return;
    }
    final before = _railBefore;
    if (target.round >= before) {
      _reaching = null;
      _syncRail();
      _jumpLoaded(target.round - before);
      return;
    }
    if (!feed.more || target.requests >= railReachRequests) {
      _reaching = null;
      _syncRail();
      showToast(context, !feed.more ? '已加载至最早记录，未能定位到目标轮次' : '较早记录较多，已定位至当前已加载的最早轮次', close: '关闭提示');
      _jumpLoaded(0);
      return;
    }
    _reaching = (round: target.round, requests: target.requests + 1, at: target.at);
    (feed as TranscriptRounds).loadOlderPrompts(before - target.round);
  }

  /// 清單要更早的一批：還在列大綱就多列大綱（只讀提問的開頭，很快），列完了才往前讀對話。
  void _listOlder(int count) {
    final more = _outline?.moreOutline;
    if (_rail.outlining && more != null) {
      more(count);
    } else {
      _railOlder(count);
    }
  }

  /// 往前讀到至少多這麼多則你的訊息為止（不會數訊息的紀錄照一般的往前讀）。
  void _railOlder(int count) {
    final feed = widget.feed;
    if (feed is TranscriptRounds) {
      (feed as TranscriptRounds).loadOlderPrompts(count);
    } else {
      feed.loadOlder();
    }
  }

  /// 某一輪的詳情（長按選一輪時停住浮出）：最後一輪還在做時算進行中（跟工作中的膠囊同一個條件）。
  RailDetail? _railDetail(String key) => railDetail(_items, key, live: _live(widget.feed.timeline));

  /// 整個會話目前是否仍在進行（共用工作膠囊、目前命令小卡、團隊工作膠囊與後台命令膠囊一律照它，不因分頁切換消失）。
  bool _sessionLive(Timeline timeline) =>
      chatLive(
        running: widget.running,
        working: widget.live,
        waiting: widget.waiting != null,
        open: timeline.open != null,
        pending: widget.pending,
      ) ||
      (widget.compacting && widget.running && !widget.pending);

  /// 目前這個分頁的最後一輪是否仍在進行（步驟不收起、最後一段工具轉圈與最新一組命令展開、不補假收尾列、輪次詳情）。
  bool _live(Timeline timeline) => !widget.elsewhere && _sessionLive(timeline);

  /// closeLastRound 的上一次：同一份紀錄沿用同一份結果（網頁端的 useMemo），補上的收尾列每次都是同一個物件。
  List<Item>? _closedFrom;
  List<Item> _closed = const [];

  /// 畫出來的項目（網頁端 Conversation 的 `items`）：CLI 停下了、最後一輪卻沒有收尾列（紀錄還沒寫一輪結束，或 SDK 跑的
  /// 對話不寫）時補上一個，照樣能複製、回到提問，做完的過程照樣收起。這一輪還在進行或仍有後台命令執行時絕不補假收尾列；
  /// 進行中若尾端出現尚未徹底完結的收尾列，暫時隱藏以避免誤導性的結束按鈕與測試卡片。回到某一輪之前藏起來的那一段先拿掉。
  List<Item> _shownOf(Timeline timeline) {
    final unrewound = _unrewound(timeline.items);
    // 團隊頁的分頁先挑這一頁的幾輪（同一份紀錄挑出同一份清單，下面收尾的快取照樣用得上），再照這一頁最後一輪收尾。
    final recorded = widget.select?.call(unrewound) ?? unrewound;
    if (_live(timeline)) {
      if (recorded.isNotEmpty && recorded.last is TurnItem) {
        return recorded.sublist(0, recorded.length - 1);
      }
      return recorded;
    }
    if (widget.shells != null) return recorded;
    if (!identical(recorded, _closedFrom)) {
      _closedFrom = recorded;
      _closed = closeLastRound(recorded);
    }
    return _closed;
  }

  /// [_unrewound] 的上一次：同一份紀錄、同一段沿用同一份結果。
  List<Item>? _rewoundFrom;
  ({String from, String to})? _rewoundRange;
  List<Item> _rewoundItems = const [];

  /// 拿掉回到某一輪之前藏起來的那一段（網頁端 SessionView 的 shownTimeline）：找不到兩端、或順序不對時照原樣。
  List<Item> _unrewound(List<Item> items) {
    final range = widget.rewound;
    if (range == null) return items;
    if (identical(items, _rewoundFrom) && range == _rewoundRange) return _rewoundItems;
    _rewoundFrom = items;
    _rewoundRange = range;
    final from = items.indexWhere((item) => item.key == range.from);
    final to = items.indexWhere((item) => item.key == range.to);
    return _rewoundItems = from < 0 || to < from ? items : [...items.take(from), ...items.skip(to + 1)];
  }

  /// 往前讀到收尾列 [key] 那一輪的提問，傳回它的 key（網頁端 TurnFooter 的 locate）；讀不到傳回 null。
  Future<String?> _promptOf(String key) async {
    String? prompt() => switch (_shownOf(widget.feed.timeline).where((item) => item.key == key).firstOrNull) {
      final TurnItem footer => footer.prompt,
      _ => null,
    };
    if (prompt() case final found?) return found;
    await _findPrompt(key);
    if (!mounted) return null;
    // 讀進來的那一段畫好了才交出去（捲過去時照畫好的清單找那一項）。
    await WidgetsBinding.instance.endOfFrame;
    return mounted ? prompt() : null;
  }

  /// 跳到某一則：收起清單那一頁，捲到它的頂端在畫面頂端往下 12，閃一下（網頁端 scrollToItem）。先前點的那一輪讀到了也
  /// 不再跳過去。
  void _jumpTo(String key) {
    if (_reaching != null) {
      _reaching = null;
      _syncRail();
    }
    final page = _railPage;
    if (page != null && page.mounted) Navigator.of(page).maybePop();
    final unit = _unitOfItem[key];
    if (unit == null) return;
    setState(() => _flash = (key: key, at: DateTime.now().millisecondsSinceEpoch));
    WidgetsBinding.instance.addPostFrameCallback((_) => _reveal(unit, 0, top: true, key: key));
  }

  /// 選取範圍變了（選的時候、捲動時、內容變了）：選好了的話照新的位置擺工具列；選取消失時藏起來。排版中也會送來，
  /// 等這一格畫完再量。
  void _selectionMoved() {
    if (!_selecting) _afterFrame(_measureQuote);
  }

  /// 不在畫的中途就馬上做；在畫的中途（排版時送來的通知）等這一格畫完。選好了的通知可能在畫完之後的回呼裡送來，
  /// 這時排進下一格的回呼不一定有下一格，所以直接做。
  void _afterFrame(VoidCallback action) {
    final phase = SchedulerBinding.instance.schedulerPhase;
    if (phase == SchedulerPhase.idle || phase == SchedulerPhase.postFrameCallbacks) {
      action();
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) => action());
    }
  }

  /// 選字開始或選好了（SelectableRegion 的選取狀態）：選的時候藏起來，選好了才量。
  void _selectionStatus(bool changing) {
    _quoteDelegate.changing = changing;
    _selecting = changing;
    _afterFrame(() {
      if (!mounted) return;
      if (!changing) return _measureQuote();
      if (_quote != null) setState(() => _quote = null);
    });
  }

  /// 量選取範圍，算工具列的位置（網頁端 QuoteBar 的 measure）。
  void _measureQuote() {
    if (!mounted || _selecting) return;
    void hide() {
      if (_quote != null) setState(() => _quote = null);
    }

    final geometry = _quoteDelegate.value;
    final start = geometry.startSelectionPoint;
    final end = geometry.endSelectionPoint;
    if ((widget.onQuote == null && widget.onAside == null) ||
        geometry.status != SelectionStatus.uncollapsed ||
        start == null ||
        end == null) {
      return hide();
    }
    final raw = _quoteDelegate.getSelectedContent()?.plainText ?? '';
    final code = _quoteCode.covers(raw);
    final text = cleanQuote(raw, code: code);
    final container = _quoteKey.currentContext?.findRenderObject();
    final pane = _paneKey.currentContext?.findRenderObject();
    final list = _listBox;
    if (text.isEmpty || container is! RenderBox || pane is! RenderBox || list == null) return hide();
    // 選取的兩端在對話區裡的位置（選取點在那一行的底部，往上一個行高是那一行的頂端）。
    Offset local(Offset point) => pane.globalToLocal(container.localToGlobal(point));
    final a = local(start.localPosition);
    final b = local(end.localPosition);
    final top = math.min(a.dy - start.lineHeight, b.dy - end.lineHeight);
    final bottom = math.max(a.dy, b.dy);
    // 整段捲出了對話區：先藏起來，捲回來再出現。
    final viewTop = pane.globalToLocal(list.localToGlobal(Offset.zero)).dy;
    final viewBottom = pane.globalToLocal(list.localToGlobal(Offset(0, list.size.height))).dy;
    if (bottom < viewTop || top > viewBottom) return hide();
    // 同一行時在兩端中間；跨行時選取範圍大致是整欄，放在對話區中間。
    final center = (a.dy - b.dy).abs() < 1 ? (a.dx + b.dx) / 2 : pane.size.width / 2;
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    final hasBottomBar = _hasBottomOverlay || _away.value.away || _waitingOffscreen.value;
    final mobileLiftedJump = UiScale.mobileOf(context) && _hasBottomOverlay && _away.value.away;
    final place = quotePlace(
      top: top,
      bottom: bottom,
      center: center,
      height: pane.size.height,
      touch: touch,
      bottomInset: mobileLiftedJump ? 92 * px : (hasBottomBar ? 56 * px : 0),
    );
    final quote = _quote;
    if (quote != null && quote.text == text && quote.code == code && quote.place == place) return;
    setState(() => _quote = (text: text, code: code, place: place));
  }

  /// 本幀底部是否有懸浮膠囊（供選字工具列避讓底部浮層）。
  var _hasBottomOverlay = false;

  /// 按了「复制」：將選中的字放進剪貼簿並取消選取。
  void _quoteCopy() {
    final quote = _quote;
    if (quote == null) return;
    unawaited(Clipboard.setData(ClipboardData(text: quote.text)));
    _selectionArea.currentState?.selectableRegion.clearSelection();
    setState(() => _quote = null);
    showToast(context, '已复制选中内容', success: true, close: '关闭提示');
  }

  /// 按了「引用」或「顺便问」：交出選到的字，取消選取。
  void _quoteAction(void Function(String text, bool code)? action) {
    final quote = _quote;
    if (quote == null || action == null) return;
    action(quote.text, quote.code);
    _selectionArea.currentState?.selectableRegion.clearSelection();
    setState(() => _quote = null);
  }

  /// 電腦上按 Ctrl+F（Mac 是 ⌘F）打開搜尋；搜尋列開著時按 Esc 關閉（焦點不在搜尋框內也生效）。
  bool _shortcut(KeyEvent event) {
    if (event is! KeyDownEvent || !mounted) return false;
    if (event.logicalKey == LogicalKeyboardKey.escape && _findOpen) {
      final composing = _findInput.value.composing;
      if (composing.isValid && !composing.isCollapsed) return false;
      if (!TickerMode.valuesOf(context).enabled ||
          CodeEditorState.hasFocus ||
          ModalRoute.isCurrentOf(context) == false ||
          contextMenuOpen ||
          MenuFocus.holds(FocusManager.instance.primaryFocus?.context)) {
        return false;
      }
      _closeFind();
      return true;
    }
    if (event.logicalKey != LogicalKeyboardKey.keyF) return false;
    final keyboard = HardwareKeyboard.instance;
    final mac = defaultTargetPlatform == TargetPlatform.macOS || defaultTargetPlatform == TargetPlatform.iOS;
    if ((mac ? !keyboard.isMetaPressed : !keyboard.isControlPressed) ||
        keyboard.isAltPressed ||
        keyboard.isShiftPressed) {
      return false;
    }
    if (!TickerMode.valuesOf(context).enabled || _items.isEmpty) return false;
    // 焦點在右側欄的程式碼編輯器裡：⌘F 是編輯器的搜尋（網頁端兩個都打開，是網頁端的錯）。
    if (CodeEditorState.hasFocus) return false;
    // 不放搜尋的（子代理的過程），或上面蓋著一頁、一個對話框時不打開（網頁端有面板開著時也不打開）。
    if (!widget.search || ModalRoute.isCurrentOf(context) == false) return false;
    _openFind();
    return true;
  }

  /// 捲動中：排版時跳過去（jumpTo）或動畫回呼途中也會送捲動的通知，延到格末並以最後一次的狀態為準。
  void _setScrolling(bool scrolling) {
    _wantScrolling = scrolling;
    void apply() {
      _scrollingQueued = false;
      if (!mounted) return;
      if (_scrolling.value != _wantScrolling) {
        _scrolling.value = _wantScrolling;
      }
      _restSoon();
    }

    final phase = SchedulerBinding.instance.schedulerPhase;
    if (phase != SchedulerPhase.persistentCallbacks) {
      apply();
    } else if (!_scrollingQueued) {
      _scrollingQueued = true;
      WidgetsBinding.instance.addPostFrameCallback((_) => apply());
    }
  }

  void _setMotion(bool active) {
    _wantMotion = active;
    void apply() {
      _motionQueued = false;
      if (!mounted || _inMotion.value == _wantMotion) return;
      _inMotion.value = _wantMotion;
    }

    final phase = SchedulerBinding.instance.schedulerPhase;
    if (phase != SchedulerPhase.persistentCallbacks) {
      apply();
    } else if (!_motionQueued) {
      _motionQueued = true;
      WidgetsBinding.instance.addPostFrameCallback((_) => apply());
    }
  }

  void _noteMotion(ScrollNotification notification) {
    if (notification.depth != 0) return;
    if (notification is ScrollStartNotification || notification is ScrollUpdateNotification) {
      _motionIdle?.cancel();
      if (!_wantMotion) _setMotion(true);
      if (!_wantScrolling && notification is! ScrollStartNotification) {
        _motionIdle = Timer(const Duration(milliseconds: 90), () {
          if (mounted && !_wantScrolling) _setMotion(false);
        });
      }
    } else if (notification is ScrollEndNotification) {
      _motionIdle?.cancel();
      _motionIdle = Timer(const Duration(milliseconds: 90), () {
        if (mounted && !_wantScrolling) _setMotion(false);
      });
    }
  }

  void _openFind() {
    setState(() => _findOpen = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _findFocus.requestFocus();
      _findInput.selection = TextSelection(baseOffset: 0, extentOffset: _findInput.text.length);
    });
  }

  void _closeFind() {
    setState(() {
      _findOpen = false;
      _findInput.clear();
      _sent = '';
      _query = '';
      _hits = const [];
      _current = null;
      _markdownHits.clear();
      _resetRemote();
    });
  }

  /// 送出：照輸入框裡的字與範圍搜。「已加载」畫好後從看得到的範圍往上找最近的一處；「全部记录」向後端搜，畫面上
  /// 看得到的符合處照樣標示，點了結果才有目前這一處。
  void _submitFind([bool? scope]) {
    final text = _findInput.text.trim();
    final all = (scope ?? _all) && _remote != null;
    setState(() {
      _all = all;
      _sent = text;
      _query = foldText(text);
      _current = null;
      _seek = !all && text.isNotEmpty;
      _markdownHits.clear();
      _resetRemote();
    });
    // 關鍵字有中文時才載入簡繁對照（插件提供），載好後重找一次（見 _foldingChanged）。
    if (!all && searchFolding.canFold && searchFolding.map == null && han.hasMatch(text)) searchFolding.load();
    if (all && text.isNotEmpty) _searchAll(text);
  }

  /// 換範圍：有字就照新的範圍再搜一次；沒有字只換範圍。
  void _scope(bool all) {
    if (_findInput.text.trim().isNotEmpty) {
      _submitFind(all);
    } else {
      setState(() {
        _all = all;
        _resetRemote();
      });
    }
  }

  void _resetRemote() {
    _request += 1;
    _locating = null;
    _found = null;
    _selected = null;
    _locatingAt = null;
    _lost = null;
  }

  /// 在全部記錄裡找（後端），結果新的在前；換了關鍵字時前一次的結果不算數。
  Future<void> _searchAll(String text) async {
    final remote = _remote;
    if (remote == null) return;
    final id = ++_request;
    setState(() => _found = (query: text, results: null, error: null));
    try {
      // 「全部记录」也簡繁不分：關鍵字有中文時先載入對照，交給後端用得到的那幾組。
      var map = searchFolding.map;
      if (map == null && searchFolding.canFold && han.hasMatch(text) && await searchFolding.load()) {
        map = searchFolding.map;
      }
      if (!mounted || id != _request) return;
      final results = await remote.searchAll(text, folds: foldPairs(text, map));
      if (mounted && id == _request) setState(() => _found = (query: text, results: results, error: null));
    } on ApiError catch (error) {
      if (mounted && id == _request) setState(() => _found = (query: text, results: null, error: error.message));
    }
  }

  /// 點了「全部记录」的第幾處：往前讀到那裡（已經讀進來就直接）、捲過去，在那一項裡標示目前這一處。
  void _locate(int index) {
    final results = _found?.results;
    if (results == null || index < 0 || index >= results.hits.length) return;
    final hit = results.hits[index];
    final conversation = _remote?.conversation;
    final changed = conversation != null && results.agentSessionId != null && conversation != results.agentSessionId;
    setState(() {
      _selected = index;
      _lost = changed ? '对话已更换，请重新搜索' : null;
      _locating = changed ? null : (hit: hit, tries: 0);
      _locatingAt = changed ? null : index;
    });
    if (!changed) WidgetsBinding.instance.addPostFrameCallback((_) => _stepLocate());
  }

  /// 往前讀到那一處（一次讀不到再讀，最多 6 次），讀到了就捲過去；找不到時說定位不到。
  void _stepLocate() {
    final pending = _locating;
    final remote = _remote;
    final feed = widget.feed;
    if (!mounted || pending == null || remote == null || feed.older) return;
    final hit = pending.hit;
    final start = remote.start;
    final loaded = start == null || hit.offset >= start;
    // 分頁時照整份紀錄找（那一處可能在另一頁）。
    final all = widget.select == null ? _items : _unrewound(feed.timeline.items);
    final key = loaded ? jumpKey(all, uuid: hit.uuid, at: hit.at, prompt: hit.prompt) : 'older';
    if (key == 'older' && feed.more && pending.tries < 6) {
      _locating = (hit: hit, tries: pending.tries + 1);
      remote.loadOlderTo(hit.offset);
      return;
    }
    final found = key != null && key != 'older';
    final away = found && widget.select != null && !_items.any((item) => item.key == key);
    if (away && widget.onElsewhere != null) {
      // 在另一頁：換過去後這一頁的對話（連同搜尋）整份換掉，由那一頁捲過去。結果清單上那一處的轉圈先收起。
      setState(() {
        _locating = null;
        _locatingAt = null;
      });
      widget.onElsewhere!(key);
      return;
    }
    setState(() {
      _locating = null;
      _locatingAt = null;
      if (!found) _lost = '未能定位到这一处';
    });
    if (found) WidgetsBinding.instance.addPostFrameCallback((_) => _focusItem(key));
  }

  /// 捲到那一項，目前這一處是那一項裡的第一處（沒有符合處時只捲過去）。
  void _focusItem(String key) {
    final unit = _unitOfItem[key];
    if (!mounted || unit == null) return;
    final at = _hits.indexWhere((hit) => hit.unit == unit);
    if (at >= 0) {
      _select(at);
    } else {
      setState(() => _current = null);
      WidgetsBinding.instance.addPostFrameCallback((_) => _reveal(unit, 0, whole: true, key: key));
    }
  }

  /// 一段字有幾處符合。
  int _markdownCount(String text) {
    if (_markdownHits.length > 2000) _markdownHits.clear();
    return _markdownHits[(_query, text)] ??= markdownFindCount(text, _query);
  }

  int _blockHits(FindBlock block) =>
      block.markdown ? _markdownCount(block.text) : findMatches(block.text, _query).length;

  bool _itemHit(Item item) => findBlocks(item, agentTools: agentTools).any((block) => _blockHits(block) > 0);

  /// 每個單位裡的符合處（收起來的過程有符合時已經展開，裡面的各項各自是單位）。
  List<FindHit> _findHits(List<_Unit> units, List<Item> items) => [
    for (final (index, unit) in units.indexed)
      if (unit.fold == null && unit.insert == null)
        for (var at = unit.start; at < unit.end; at++)
          for (final block in findBlocks(items[at], agentTools: agentTools))
            for (var nth = 0, count = _blockHits(block); nth < count; nth++) (unit: index, block: block.key, nth: nth),
  ];

  /// 送出後找最近的一處：看得到的範圍最下面那一個單位以上、最近的一處；上面都沒有就取最新的一處。
  void _seekNearest() {
    _seek = false;
    if (!mounted || _hits.isEmpty) return;
    final bottom = _bottomShown();
    var index = bottom == null ? -1 : _hits.lastIndexWhere((hit) => hit.unit <= bottom);
    if (index < 0) index = _hits.length - 1;
    _select(index);
  }

  /// 往更早（1）或更新（−1）的一處，到底就繞回另一端；「全部记录」照清單移動（清單新的在前）。
  void _moveFind(int step) {
    if (_all) {
      final results = _found?.results;
      final next = results == null ? null : nextHit(_selected, step, results.hits.length);
      if (next != null) _locate(next);
      return;
    }
    final total = _hits.length;
    if (total == 0) return;
    final active = _current == null ? (step > 0 ? -1 : 0) : total - 1 - _currentAt;
    _select(total - 1 - nextActive(active, step, total));
  }

  void _select(int index) {
    final hit = _hits[index];
    _target.range = null;
    setState(() {
      _current = (block: hit.block, nth: hit.nth);
      _currentAt = index;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => _reveal(hit.unit, 0));
  }

  /// 清單在畫面上的範圍。
  Rect? _viewport() {
    final list = _listBox;
    return list == null ? null : Offset.zero & list.size;
  }

  /// 對話清單（捲動區）。
  RenderBox? get _listBox {
    final box = _listKey.currentContext?.findRenderObject();
    return box is RenderBox && box.hasSize && box.attached ? box : null;
  }

  /// 一個元件（或它裡面的 [rect]）在對話清單裡的位置：清單自己的座標，跟捲動的位置同一種單位。電腦上整個畫面放大了 14/13，
  /// 畫面上的座標差不能直接加減捲動的位置（以前跳過去會停偏，越遠偏越多）。
  Rect? _inList(RenderObject? object, [Rect? rect]) {
    final list = _listBox;
    if (list == null || object is! RenderBox || !object.hasSize || !object.attached) return null;
    return MatrixUtils.transformRect(object.getTransformTo(list), rect ?? Offset.zero & object.size);
  }

  /// 看得到的單位裡最下面的那一個（照位置）。
  int? _bottomShown() {
    final view = _viewport();
    if (view == null) return null;
    int? bottom;
    for (final MapEntry(:key, value: context) in _shown.entries) {
      final index = _indexOf[key];
      final rect = index == null ? null : _inList(context.findRenderObject());
      if (rect == null) continue;
      if (rect.top < view.bottom && rect.bottom > view.top && (bottom == null || index! > bottom)) bottom = index;
    }
    return bottom;
  }

  /// 目前這一處的字框（折行時一行一個），座標是 [object] 自己的：照範圍量（長的一段字只捲到那一處）；量不到時是整段字。
  ({RenderBox object, List<Rect> boxes})? _targetBoxes() {
    final object = _target.key.currentContext?.findRenderObject();
    if (object is! RenderBox || !object.hasSize) return null;
    RenderParagraph? paragraph;
    void visit(RenderObject child) {
      if (paragraph != null) return;
      if (child is RenderParagraph) {
        paragraph = child;
        return;
      }
      child.visitChildren(visit);
    }

    visit(object);
    final range = _target.range;
    final text = paragraph;
    if (text != null && range != null) {
      final boxes = text.getBoxesForSelection(TextSelection(baseOffset: range.$1, extentOffset: range.$2));
      if (boxes.isNotEmpty) return (object: text, boxes: [for (final box in boxes) box.toRect()]);
    }
    return (object: object, boxes: [Offset.zero & object.size]);
  }

  /// 目前這一處在畫面上的位置。
  Rect? _targetRect() {
    final target = _targetBoxes();
    return target == null ? null : _inList(target.object, target.boxes.first);
  }

  /// 目前這一處在左右捲動的表格、程式碼裡時，把它整段捲進來，左右各留 [margin]（右緣的漸隱蓋住 24）。
  void _revealAcross(double margin) {
    final target = _targetBoxes();
    final within = _target.key.currentContext;
    if (target == null || within == null) return;
    final scroll = Scrollable.maybeOf(within, axis: Axis.horizontal);
    // 對話外層的左右捲動（分頁）不歸這裡管。
    if (scroll == null || scroll == Scrollable.maybeOf(context, axis: Axis.horizontal)) return;
    final frame = scroll.context.findRenderObject();
    if (frame is! RenderBox || !frame.hasSize) return;
    final rect = MatrixUtils.transformRect(
      target.object.getTransformTo(frame),
      target.boxes.reduce((all, box) => all.expandToInclude(box)),
    );
    final position = scroll.position;
    final before = rect.left - margin;
    final after = rect.right + margin - frame.size.width;
    // 比畫面還寬時從頭開始顯示。
    final by = before < 0 ? before : math.min(before, math.max(0.0, after));
    final to = (position.pixels + by).clamp(position.minScrollExtent, position.maxScrollExtent);
    if ((to - position.pixels).abs() < 0.5) return;
    position.animateTo(to, duration: const Duration(milliseconds: 220), curve: tapEase);
  }

  /// 這個單位在畫面上的位置（還沒畫出來是 null）。
  Rect? _unitRect(int unit) {
    for (final MapEntry(:key, value: context) in _shown.entries) {
      if (_indexOf[key] != unit) continue;
      final rect = _inList(context.findRenderObject());
      if (rect != null) return rect;
    }
    return null;
  }

  /// 捲到目前這一處（[whole] 時捲到整個單位）：不在畫面上（上下各留 24）時捲到畫面上方約三分之一。還沒畫出來時
  /// 先往它那邊跳（照畫面上各單位的平均高度估多遠），畫好再找；跳過頭了就在跳過的兩個位置中間找（[floor] 是它還在
  /// 更早那邊時的位置，[ceiling] 是它在更新那邊時的位置），很長的回覆讓平均高度估不準時也找得到。
  void _reveal(
    int at,
    int tries, {
    bool whole = false,
    bool top = false,
    bool instant = false,
    String? key,
    double? floor,
    double? ceiling,
  }) {
    if (!mounted || !_scroll.hasClients || tries > 60) return;
    // 照那一項找它現在在第幾個單位：估過頭捲到頂端時會往前讀進更早的內容，前面多了單位，記著的位置就指到別處。
    final unit = key == null ? at : _indexOf[key] ?? _unitOfItem[key];
    if (unit == null) return;
    final view = _viewport();
    if (view == null) return;
    final position = _scroll.position;
    void again({double? floor, double? ceiling}) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _reveal(
          unit,
          tries + 1,
          whole: whole,
          top: top,
          instant: instant,
          key: key,
          floor: floor,
          ceiling: ceiling,
        ),
      );
      WidgetsBinding.instance.ensureVisualUpdate();
    }

    final rect = whole || top ? _unitRect(unit) : _targetRect();
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    if (rect != null && top) {
      final topInset = _topInsetOf(context, view.width, unit);
      final to = (position.pixels + view.top + topInset - rect.top).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      );
      if ((to - position.pixels).abs() > 0.5) {
        if (instant || MediaQuery.disableAnimationsOf(context)) {
          _scroll.jumpTo(to);
        } else {
          _scroll.animateTo(to, duration: const Duration(milliseconds: 260), curve: tapEase);
        }
      }
      return;
    }
    if (rect != null) {
      if (!whole) _revealAcross(28 * px);
      final edge = math.max(24 * px, _topInsetOf(context, view.width, unit));
      if (rect.top >= view.top + edge && rect.bottom <= view.bottom - 24 * px) return;
      // 清單是反過來的：捲動位置變大，內容往下移。
      final to = (position.pixels + view.top + view.height / 3 - rect.top).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      );
      _scroll.animateTo(to, duration: const Duration(milliseconds: 220), curve: tapEase);
      return;
    }
    // 還沒建出來：照估的高度直接從它接著排，停在大概的地方，畫好再照真的位置停準。
    if (tries == 0) {
      final index = _leadCount + _units.length - 1 - unit;
      final at = top ? _topInsetOf(context, view.width, unit) : view.height / 3;
      if (_seekRow(index, 0, at)) {
        instant = true;
        return again();
      }
    }
    final shown = [for (final key in _shown.keys) ?_indexOf[key]];
    if (shown.isEmpty) {
      // 跳到內容外面（清單的總高是照畫出來的估的，很長的回覆會讓它估得太高）：這一格什麼都沒畫出來，等位置拉回
      // 內容裡再找。
      return again(floor: floor, ceiling: ceiling);
    }
    final low = shown.reduce(math.min);
    final high = shown.reduce(math.max);
    if (unit >= low && unit <= high) return;
    // 清單是反過來的：它比畫出來的早，要往上捲（位置變大）；比畫出來的新，往下捲。
    final older = unit < low;
    final pixels = position.pixels;
    final nextFloor = older ? pixels : floor;
    final nextCeiling = older ? ceiling : pixels;
    double to;
    if (older ? nextCeiling != null : nextFloor != null) {
      // 跳過頭了：在兩個位置中間找。
      to = (nextFloor! + nextCeiling!) / 2;
    } else {
      // 照畫面上各單位的平均高度估計要捲多遠（很遠時一次跳過去，不必一頁一頁捲）。
      var total = 0.0;
      var counted = 0;
      for (final context in _shown.values) {
        final box = context.findRenderObject();
        if (box is RenderBox && box.hasSize) {
          total += box.size.height;
          counted++;
        }
      }
      final average = counted == 0 ? view.height : total / counted;
      final distance = older ? (low - unit) * average : (unit - high) * average;
      final step = math.max(view.height * 0.9, distance);
      to = older ? pixels + step : pixels - step;
    }
    _scroll.jumpTo(to.clamp(position.minScrollExtent, position.maxScrollExtent));
    again(floor: nextFloor, ceiling: nextCeiling);
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  /// 捲到頂端附近（清單是反過來的：往「後」是往上）：往前讀（見 [_fillOlder]）。離最新的地方遠了（超過 48）就出現「回到
  /// 最新」；清單裡的元件自己把畫面捲回原處（[ChatScrollHold]）的那一下不算。
  void _nearTop() {
    if (!_scroll.hasClients) return;
    final pixels = _scroll.position.pixels;
    final away = pixels > 48;
    if (!_holding && away != _away.value.away) {
      _away.value = (away: away, read: widget.feed.events.contentCursor);
      widget.petStage?.setJumpShown(this, !_roomEmpty && away);
      if (_dockDedupActive && mounted) setState(() {});
    }
    // 往上捲了（使用者捲動、鍵盤或跳轉點）：自動往前讀重新算次數。
    if (!_holding && pixels > _olderPixels + 1) _olderAuto = 0;
    _fillOlder();
  }

  // ── 往前讀：向上捲動接近頂端時自動分輪補讀更早對話，避免反覆手動點擊載入。
  // 每次照輪讀（TranscriptFeed.loadOlder 帶 `prompts=`）；離頂端不到 [olderReach] 時自動接著讀：進入會話、每次讀完、
  // 捲到頂端都看一次，內容不滿一屏時一直讀到填滿或讀到開頭（有上限）。團隊頁分頁挑完是空的也走這一套。 ──

  /// 離頂端不到這麼遠就往前讀（原本捲到頂端的門檻）。
  static const olderReach = 600.0;

  /// 沒有往上捲、沒有點按時，接連自動往前讀的上限。每次至少多出三輪（olderPrompts），三次還填不滿一屏多半是整段都收起來
  /// 或藏起來的紀錄；後端一次最多讀 24 MB，三次約 72 MB，不讓一份很大的紀錄在進入會話時連續讀下去。之後往上捲或點
  /// 「读取更早的内容」再讀。
  static const olderAutoMax = 3;

  /// 接連自動往前讀了幾次（往上捲、點按、換了資料來源時歸零）。
  var _olderAuto = 0;

  /// 上一次自動往前讀時清單捲到哪裡：之後往上捲過才算使用者又要更早的。
  var _olderPixels = 0.0;

  /// 上一次往前讀沒有讀到新內容（不再自動讀，等使用者點）。
  var _olderStuck = false;

  /// 上一次往前讀實際發生錯誤（拋出例外或真實 TranscriptFeed 讀取失敗）：顯示「加载失败，点击重试」。
  var _olderFailed = false;

  var _fillQueued = false;

  /// 排版完成後看要不要自動往前讀（每次畫完都排一次，同一格只排一個）。
  void _queueFill() {
    if (_fillQueued) return;
    _fillQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _fillQueued = false;
      _fillOlder();
    });
  }

  /// 前面還有內容、離頂端不到 [olderReach]：自動往前讀。跳轉點、「全部记录」正在往前讀到某一處時由它們自己讀。
  void _fillOlder() {
    if (!mounted || !_scroll.hasClients || widget.insertsOnly) return;
    final feed = widget.feed;
    if (!feed.loaded || !feed.more || feed.older || _olderStuck || _olderAuto >= olderAutoMax) return;
    if (_reaching != null || _locating != null) return;
    if (_scroll.position.extentAfter >= olderReach) return;
    _olderAuto++;
    _olderPixels = _scroll.position.pixels;
    _readOlder();
  }

  /// 點「读取更早的内容」或「加载失败，点击重试」：讀失敗過、自動讀到上限都照讀，之後重新算。
  void _tapOlder() {
    _olderAuto = 0;
    if (_olderStuck || _olderFailed) {
      setState(() {
        _olderStuck = false;
        _olderFailed = false;
      });
    } else {
      _olderStuck = false;
      _olderFailed = false;
    }
    _readOlder();
  }

  Future<void> _readOlder() async {
    final feed = widget.feed;
    if (!feed.more || feed.older) return;
    final count = feed.events.length;
    var failed = false;
    try {
      await feed.loadOlder();
    } catch (_) {
      failed = true;
    }
    if (!mounted || !identical(widget.feed, feed)) return;
    // 讀完沒有多出內容、前面仍有：不再自動重試；若拋出例外或真實 TranscriptFeed 讀取失敗則顯式提示「加载失败，点击重试」。
    final noProgress = feed.more && feed.events.length == count;
    final stuck = failed || noProgress;
    final showFailed = failed || (feed is TranscriptFeed && noProgress);
    if (stuck != _olderStuck || showFailed != _olderFailed) {
      setState(() {
        _olderStuck = stuck;
        _olderFailed = showFailed;
      });
    } else {
      _olderStuck = stuck;
      _olderFailed = showFailed;
    }
    _queueFill();
  }

  /// 往上翻閱，離最新的地方遠了。
  final _away = ValueNotifier<({bool away, int? read})>((away: false, read: null));

  /// 清單裡的元件正在把畫面捲回原處（見 [ChatScrollHold]）。
  var _holding = false;

  void _hold(VoidCallback scroll) {
    _holding = true;
    try {
      scroll();
    } finally {
      _holding = false;
    }
  }

  void _toLatest() {
    if (!_scroll.hasClients) return;
    _away.value = (away: _away.value.away, read: widget.feed.events.contentCursor);
    // 離得很遠時先跳到附近再捲：一路捲過去要排完中間的每一項。
    final position = _scroll.position;
    if (position.pixels > position.viewportDimension * 6 && _seekList.seek(0)) {
      _scroll.jumpTo(position.viewportDimension * 0.8);
    }
    _scroll.animateTo(0, duration: const Duration(milliseconds: 280), curve: tapEase);
  }

  /// 把清單的第 [index] 列（由新到舊）的 [share] 處停在頁面往下 [at] 的地方。已經建出來的照真的位置，還沒的照估的高度從它接著
  /// 排；都只要一格。建不出來時傳回 false。
  bool _seekRow(int index, double share, double at) {
    final view = _viewport();
    if (view == null || !_scroll.hasClients || index < 0 || index >= _rows.rows.length) return false;
    final position = _scroll.position;
    final rect = _inList(_shown[_rows.rows[index].key]?.findRenderObject());
    if (rect != null) {
      _scroll.jumpTo(
        (position.pixels + view.top + at - rect.top - rect.height * share).clamp(
          position.minScrollExtent,
          position.maxScrollExtent,
        ),
      );
      return true;
    }
    if (!_seekList.seek(index)) return false;
    // 清單是反過來排的：位置從最下面算起。
    final below = _rows.bottom + _rows.before(index) + _rows.extent(index) * (1 - share);
    _scroll.jumpTo(math.max(0, below - (view.height - at)));
    return true;
  }

  /// 縮影點了、拖到某一處：把那一項的 [share] 處停在頁面中間。
  void _seekSpot(String key, double share) {
    final view = _viewport();
    final index = _rows.indexOf(key);
    if (view != null && index != null) _seekRow(index, share, view.height / 2);
  }

  /// 這一次畫的清單每一列多高、第幾輪（給縮影與 [_seekRow]）。
  void _updateRows(
    BuildContext context,
    EdgeInsets padding,
    double width,
    int lead,
    List<_Unit> units,
    List<Item> items, {
    required bool older,
    required bool footer,
  }) {
    final px = _cssPx;
    final metrics = (width: math.max(1.0, width), size: ChatText.sizeOf(context), px: px);
    _shapes.begin(metrics);
    final fold = MiniShape(30 * px, const [0.24]);
    final card = MiniShape(96 * px, const [0.7, 0.5, 0.6]);
    final rows = <MiniRow>[
      if (footer)
        MiniRow(
          key: 'waiting',
          shape: MiniShape(120 * px, const [0.8]),
          gap: 14,
          kind: MiniKind.wait,
          turn: _prompts.length - 1,
        ),
      if (lead > (footer ? 1 : 0))
        MiniRow(key: 'pending', shape: MiniShape(44 * px, const [0.4]), turn: _prompts.length - 1),
    ];
    var turn = _prompts.length - 1;
    for (var at = units.length - 1; at >= 0; at--) {
      final unit = units[at];
      final item = unit.insert == null && unit.fold == null ? items[unit.start] : null;
      final asked = item is UserItem;
      rows.add(
        MiniRow(
          key: unit.key,
          shape: unit.insert != null
              ? card
              : item == null
              ? fold
              : _shapes.of(
                  item,
                  open: item is StepsItem
                      ? (_steps[unit.key] ?? (_autoOpenStepsKey == unit.key))
                      : (_steps[unit.key] ?? _clamps.contains(unit.key)),
                ),
          gap: (asked ? 26 : 12) * px,
          kind: asked ? MiniKind.ask : MiniKind.text,
          turn: turn,
        ),
      );
      if (asked && turn >= 0 && _prompts[turn].key == item.key) turn--;
    }
    if (older) rows.add(MiniRow(key: 'older', shape: MiniShape(40 * px, const [])));
    _rows.update(rows, width: width, top: padding.top, bottom: padding.bottom, unread: _railBefore);
    // 有粗估的：下一格再補（一次只做幾毫秒，不卡住這一格）。
    if (_shapes.rough) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() {});
      });
    }
  }

  /// 每一輪從哪一個單位開始（停在頁頂的那一句照它找）：你的話與斜線命令；中途插入的不算。
  PinTurns _pinTurnsOf(List<Item> items) {
    final turns = <int>[];
    final owners = _pinItems = <Item>[];
    var prompt = 0;
    for (final item in items) {
      final asked = item is UserItem && prompt < _prompts.length && _prompts[prompt].key == item.key;
      if (asked) prompt++;
      if (!asked && item is! CommandItem) continue;
      final unit = _unitOfItem[item.key];
      if (unit == null || (turns.isNotEmpty && turns.last >= unit)) continue;
      turns.add(unit);
      owners.add(item);
    }
    return PinTurns(
      turns: turns,
      units: _indexOf,
      ask: (turn) {
        final item = owners[turn];
        return item is UserItem && widget.userItem?.call(item)?.replace == null;
      },
      earlier: _railBefore > 0 && (_outline?.outline.isNotEmpty ?? false),
    );
  }

  /// 停在頁頂的那一句（[turn] 是第幾輪，-1 是讀進來的第一輪再前面那一輪）：跟清單裡的泡泡同一個元件，只留一行。
  Widget _pinned(BuildContext context, int turn, double width) {
    final earlier = _outline?.outline;
    final UserItem item;
    if (turn < 0) {
      if (earlier == null || earlier.isEmpty) return const SizedBox.shrink();
      final last = earlier.last;
      item = UserItem(
        key: 'outline:${last.offset}',
        at: last.at,
        text: widget.promptText?.call(last.text, last.at) ?? last.text,
      );
    } else {
      if (turn >= _pinItems.length || _pinItems[turn] is! UserItem) return const SizedBox.shrink();
      item = _pinItems[turn] as UserItem;
    }
    final padding = _listPadding(context, width, hasBottomPill: false);
    return ChatPane(
      width: width / _cssPx,
      child: Padding(
        padding: EdgeInsets.only(left: padding.left, right: padding.right),
        child: PinnedQuestion(
          scroll: _scroll,
          onTap: () => turn < 0 ? _reach(_railBefore - 1) : _jumpTo(item.key),
          child: _withUserView(
            item,
            bare: true,
            (shown) => _UserBubble(
              item: shown,
              images: null,
              open: false,
              onToggle: () {},
              pinned: true,
              onEditPrompt: turn < 0 ? null : widget.onEditPrompt,
            ),
          ),
        ),
      ),
    );
  }

  /// 會話區窄到右上角的按鈕碰得到對話欄（上一次排版時）。
  var _paneNarrow = false;

  /// 頁頂浮著的按鈕：平常在 [top]，有一句停在頁頂時往下讓到它下面 8。
  Widget _belowPin({
    required double top,
    double? left,
    double? right,
    bool onlyNarrow = false,
    required Widget child,
  }) => ValueListenableBuilder(
    valueListenable: _pinBottom,
    child: child,
    builder: (context, bottom, child) => AnimatedPositioned(
      duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : TapMotion.fast,
      curve: tapEase,
      top: bottom <= 0 || (onlyNarrow && !_paneNarrow) ? top : math.max(top, bottom + 8 * _cssPx),
      left: left,
      right: right,
      child: child!,
    ),
  );

  List<_Unit> _unitsOf(List<Item> items, List<WorkFold> folds) {
    final units = <_Unit>[];
    _parentFold.clear();
    void single(int at) => units.add((
      key: items[at].key,
      start: at,
      end: at + 1,
      fold: null,
      open: false,
      type: items[at].type,
      insert: null,
    ));
    var at = 0;
    for (final fold in folds) {
      for (; at < fold.start; at++) {
        single(at);
      }
      // 搜尋中，收起來的過程裡有符合處就展開（網頁端 useHit）。
      if (_openFolds.contains(fold.key) || (_query.isNotEmpty && items.sublist(fold.start, fold.end).any(_itemHit))) {
        units.add((
          key: fold.key,
          start: fold.start,
          end: fold.start,
          fold: fold,
          open: true,
          type: null,
          insert: null,
        ));
        while (at < fold.end) {
          // 相鄰的步驟與思考合成一塊記錄（中途的說明把它們隔開）：展開後就是一份照順序排的清單，不是一段一段各有標題。
          // 鍵用最後一項的：往上讀進更早的內容時多出來的在前面。
          var to = at + 1;
          if (_inRecord(items[at])) {
            while (to < fold.end && _inRecord(items[to])) {
              to++;
            }
          }
          for (var index = at; index < to; index++) {
            if (_openFolds.contains(fold.key) && _query.isEmpty) _parentFold[items[index].key] = fold;
          }
          units.add((
            key: items[to - 1].key,
            start: at,
            end: to,
            fold: null,
            open: true,
            type: _inRecord(items[at]) ? ItemType.steps : items[at].type,
            insert: null,
          ));
          at = to;
        }
      } else {
        units.add((key: fold.key, start: fold.start, end: fold.end, fold: fold, open: false, type: null, insert: null));
        at = fold.end;
      }
    }
    for (; at < items.length; at++) {
      single(at);
    }
    return widget.inserts.isEmpty ? units : _withInserts(units, items);
  }

  /// 把 [Conversation.inserts] 照時間排進單位清單（規則見 [ChatInsert]）。先把單位分成一段一段：收起的過程是一段，展開的
  /// 過程連同裡面各項是一段，其他一項一段；每段的時間是它裡面最晚的一項（沒有時間的照前一段）。
  List<_Unit> _withInserts(List<_Unit> units, List<Item> items) {
    final blocks = <({int from, int to, int? at})>[];
    int? last;
    for (var i = 0; i < units.length;) {
      final unit = units[i];
      final fold = unit.fold;
      var next = i + 1;
      var (from, to) = (unit.start, unit.end);
      if (fold != null) {
        (from, to) = (fold.start, fold.end);
        if (unit.open) {
          while (next < units.length && units[next].fold == null && units[next].start < fold.end) {
            next++;
          }
        }
      }
      for (var at = from; at < to; at++) {
        final time = items[at].at;
        if (time != null && (last == null || time > last)) last = time;
      }
      blocks.add((from: i, to: next, at: last));
      i = next;
    }
    final sorted = [...widget.inserts]..sort((a, b) => a.at.compareTo(b.at));
    // 每一段後面接哪些（-1 是最上面）。
    final after = <int, List<ChatInsert>>{};
    for (final insert in sorted) {
      var place = -1;
      for (var b = 0; b < blocks.length; b++) {
        final at = blocks[b].at;
        if (at == null || at <= insert.at) {
          place = b;
        } else {
          break;
        }
      }
      if (place < 0 && widget.feed.more && !widget.insertsOnly) continue;
      (after[place] ??= []).add(insert);
    }
    _Unit unitOf(ChatInsert insert, int start) =>
        (key: 'insert:${insert.key}', start: start, end: start, fold: null, open: false, type: null, insert: insert);
    final out = <_Unit>[for (final insert in after[-1] ?? const <ChatInsert>[]) unitOf(insert, 0)];
    for (final (index, block) in blocks.indexed) {
      out.addAll(units.sublist(block.from, block.to));
      final next = units[block.to - 1].end;
      for (final insert in after[index] ?? const <ChatInsert>[]) {
        out.add(unitOf(insert, next));
      }
    }
    return out;
  }

  // 對話正文的字級與字體照設定（`.chat` 上的 `--chat-text`、`--chat-family`）：氣泡、回覆從這一層讀。
  /// 對話清單四周的留白（`.chat-scroll` 的內距）；會話畫面給了對話欄的寬度時，左右多留到清單剛好那麼寬、置中
  /// （`.chat-list` 的 `max-width: var(--column); margin: 0 auto`），捲動區照舊是整個寬度。
  /// 電腦版（寬度 768 起）是 14 18 52；觸控的裝置、或會話區不到 880 寬（右上角的搜尋圓鈕會碰到對話欄）時上面留 46，第一則
  /// 訊息從圓鈕下面開始（`@container (max-width: 880px)`；選了「较宽」時是 1150）。
  EdgeInsets _listPadding(
    BuildContext context,
    double width, {
    required bool hasBottomPill,
    bool reserveSearchWhenEmpty = false,
  }) {
    final mobile = UiScale.mobileOf(context);
    // 搜尋圓鈕只有在有紀錄項目（_items.isNotEmpty）時才繪製：有卡片但無紀錄項目（例如手機「成员」分組）不預留 46px 頂距，
    // 純空對話畫面（reserveSearchWhenEmpty: true）則維持既有頂部留白。
    final topButton = widget.search && !_findOpen && (_items.isNotEmpty || reserveSearchWhenEmpty);
    if (mobile) {
      // 泡泡、步驟與代碼往外多出 12，內距留 22：伸出去之後離螢幕邊還有 10。
      final side = columnInset(width, ChatColumn.of(context), least: 22);
      // AI 空閒且無底部膠囊時將手機下內距從 52px 降至 16px，減少底部空白。
      return EdgeInsets.fromLTRB(side, topButton ? 46 : 14, side, hasBottomPill ? 52 : 16);
    }
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    // 縮影不能因右側欄擠窄而消失，也不能蓋住文字：窄欄保留它所需的兩側留白（只有一輪的長回覆也有縮影），輸入區讓出同樣多
    // （session_screen.dart 的 `_dockSide`）。泡泡、步驟、代碼與批准卡往外多出 16：它們的外緣對齊對話欄（跟輸入卡同寬），
    // 裡面的字縮進 16。右側欄裡的子代理過程（[Conversation.search] 是 false）沒有輸入區，還沒有提問時不必讓。
    final rail = ChatColumn.of(context) != null && (widget.search || _prompts.isNotEmpty);
    final side = columnInset(width, ChatColumn.of(context), least: (rail ? 32 : 18) * px) + chatOutset(context);
    return EdgeInsets.fromLTRB(side, ((touch || _narrow(context, width)) && topButton ? 46 : 14) * px, side, 52 * px);
  }

  /// 會話區窄到對話欄會碰到右上角的搜尋圓鈕（`@container (max-width: 880px)`；選了「较宽」時是 1150）。會話區才有這個
  /// 容器查詢（`.session` 是 inline-size 的容器）；子代理的過程那類沒有對話欄寬度的地方不算。
  bool _narrow(BuildContext context, double width) {
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    return ChatColumn.of(context) != null && width / px <= (ViewPrefs.of(context).chatWidth == 'wide' ? 1150 : 880);
  }

  /// 對話清單（反過來排：第 0 個在最下面，等你的卡片在最下面，接著是最後一項，最上面是「读取更早的内容」）。
  /// 改用 `CustomScrollView(reverse: true)` 搭配 `SliverScrollAnchor(minScrollOffset: 48)`，
  /// 消除流式吐字與回合結束折疊步驟時的視口跳屏。
  Widget _list(
    BuildContext context,
    BoxConstraints box,
    int lead,
    List<_Unit> units,
    bool older,
    Widget? footer,
    List<Item> items,
    int lastStepsIndex,
    int lastAssistantIndex,
    bool live,
    bool hasBottomPill,
  ) {
    final padding = _listPadding(context, box.maxWidth, hasBottomPill: hasBottomPill);
    _roomPad = padding.bottom;
    _leadCount = lead;
    _updateRows(
      context,
      padding,
      box.maxWidth - padding.horizontal,
      lead,
      units,
      items,
      older: older,
      footer: footer != null,
    );
    // 排第一的那一項的負上外距（過程 -5、收尾列 -6／-4，網頁端 `.chat-list` 第一項照樣有）：往上挪進清單上面的留白；上面有
    // 「读取更早的内容」時挪進它下面的 8（那一列在網頁端的清單外面，不跟著挪）。
    final pull = units.isEmpty ? 0.0 : math.min(0.0, _topMargin(units.first, first: true)) * _cssPx;
    final itemCount = lead + units.length + (older ? 1 : 0);
    return ChatScrollHold(
      hold: _hold,
      // 鍵盤：清單是一組（網頁端整段對話都在 DOM 裡，Tab 照順序走完才到跳轉點與輸入卡）。清單是按需建出的，畫面外還沒建出的
      // 項目照位置排不進來：走到已建出的最上面、最下面時先捲（[_ChatTraversal]），從外面用 Tab 進來時先捲到頭（[_entered]）。
      child: FocusTraversalGroup(
        policy: _ChatTraversal(this),
        child: Focus(
          focusNode: _listFocus,
          includeSemantics: false,
          onFocusChange: _entered,
          child: SmoothWheelScroll(
            controller: _scroll,
            enabled: !UiScale.touchOf(context) && !_selecting,
            child: CustomScrollView(
              key: _listKey,
              controller: _scroll,
              reverse: true,
              shrinkWrap: true,
              semanticChildCount: itemCount,
              slivers: [
                SliverScrollAnchor(
                  minScrollOffset: 48,
                  controller: _anchor,
                  onCorrected: _onAnchorCorrected,
                  keepTop: widget.insertsOnly,
                  sliver: SliverPadding(
                    padding: older ? padding : padding.copyWith(top: padding.top + pull),
                    sliver: SeekSliverList(
                      controller: _seekList,
                      extents: _rows,
                      delegate: SliverChildBuilderDelegate(
                        (context, index) {
                          // 等你的卡片在最下面，上面是 ⚡ 送進 CLI、還沒插入的訊息（網頁端的 `.chat-pending` 在清單與卡片之間）。
                          if (index < lead && (footer == null || index > 0)) {
                            return ScrollAnchorBox(
                              key: const ValueKey('pending'),
                              child: ScrollSelectionScope(
                                delegate: _quoteDelegate,
                                // 上面那一項的負下外距（過程 -5）也算進去：網頁端它在清單的 flex 裡，清單的底跟著往上縮。
                                child: KeyedSubtree(
                                  key: _pendingKey,
                                  child: _pending(
                                    context,
                                    top: (14 + (units.isEmpty ? 0 : _bottomMargin(units.last))) * _cssPx,
                                  ),
                                ),
                              ),
                            );
                          }
                          if (index < lead) {
                            return ScrollAnchorBox(
                              key: const ValueKey('waiting'),
                              child: Padding(
                                padding: const EdgeInsets.only(top: 14),
                                child: ScrollSelectionScope(
                                  delegate: _quoteDelegate,
                                  child: KeyedSubtree(key: _footerKey, child: footer!),
                                ),
                              ),
                            );
                          }
                          index -= lead;
                          if (index == units.length) {
                            return ScrollAnchorBox(
                              key: const ValueKey('older'),
                              child: ScrollSelectionScope(
                                delegate: _quoteDelegate,
                                child: _Older(
                                  loading: widget.feed.older,
                                  failed: _olderFailed,
                                  onTap: _tapOlder,
                                  pull: pull,
                                ),
                              ),
                            );
                          }
                          final at = units.length - 1 - index;
                          final unit = units[at];
                          final top = at == 0 ? 0.0 : _spacing(units[at - 1], unit);
                          final shown = _Shown(
                            id: unit.key,
                            shown: _shown,
                            child: Builder(
                              builder: (context) =>
                                  _unit(context, unit, items, lastStepsIndex, lastAssistantIndex, live),
                            ),
                          );
                          final selectable = ScrollSelectionScope(delegate: _quoteDelegate, child: shown);
                          // 前一項的負下外距加上這一項的負上外距比間距還多（手機上收尾列緊接在步驟後面：10 − 5 − 6）：往上疊（CSS 的外距
                          // 可以是負的，Padding 不行）。
                          return ScrollAnchorBox(
                            key: ValueKey(unit.key),
                            controller: _anchor,
                            tag: unit.key,
                            topInset: top,
                            child: top < 0
                                ? PullUp(by: -top, child: selectable)
                                : Padding(
                                    padding: EdgeInsets.only(top: top),
                                    child: selectable,
                                  ),
                          );
                        },
                        childCount: itemCount,
                        // 照 key 找回同一項（展開、新內容進來時位置變了，元件與它的狀態跟著走，不重建）。
                        findChildIndexCallback: (key) {
                          if (key == const ValueKey('waiting')) return footer != null ? 0 : null;
                          if (key == const ValueKey('pending')) {
                            return lead > (footer == null ? 0 : 1) ? lead - 1 : null;
                          }
                          if (key == const ValueKey('older')) return older ? lead + units.length : null;
                          final at = key is ValueKey<String> ? _indexOf[key.value] : null;
                          return at == null ? null : lead + units.length - 1 - at;
                        },
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 清單裡能用 Tab 停的（已建出的），照畫面上由上而下、由左而右排。
  List<FocusNode> _stops() {
    final nodes = _listFocus.traversalDescendants.where((node) => node.context?.mounted ?? false).toList();
    nodes.sort((a, b) {
      final top = a.rect.top.compareTo(b.rect.top);
      return top != 0 && (a.rect.top - b.rect.top).abs() > 1 ? top : a.rect.left.compareTo(b.rect.left);
    });
    return nodes;
  }

  /// 用 Tab（[back]：Shift+Tab）從清單外面進來：清單還沒捲到頭時先捲到頭（倒排的清單，最上面是捲動的最大值），建出那一頭
  /// 的項目再把焦點放到第一個（最後一個）。最多捲幾次（捲到頭時可能讀進更早的內容，再長出來）。
  void _entered(bool focused) {
    if (!focused || _revealing || !_scroll.hasClients) return;
    final keys = HardwareKeyboard.instance;
    if (!keys.logicalKeysPressed.contains(LogicalKeyboardKey.tab)) return;
    final back = keys.isShiftPressed;
    final position = _scroll.position;
    final end = back ? position.minScrollExtent : position.maxScrollExtent;
    if ((position.pixels - end).abs() < 1) return;
    _revealing = true;
    var tries = 0;
    void settle() {
      if (!mounted || !_scroll.hasClients) return;
      final position = _scroll.position;
      final end = back ? position.minScrollExtent : position.maxScrollExtent;
      if ((position.pixels - end).abs() >= 1 && tries++ < 4) {
        position.jumpTo(end);
        WidgetsBinding.instance.addPostFrameCallback((_) => settle());
        return;
      }
      _revealing = false;
      final stops = _stops();
      if (stops.isEmpty) return;
      final target = back ? stops.last : stops.first;
      target.requestFocus();
      final context = target.context;
      if (context != null) Scrollable.ensureVisible(context);
    }

    settle();
  }

  /// 焦點在已建出的最上面（[up]）或最下面那一項、清單還能往那邊捲：捲一段、建出更多，再把焦點放到緊接著的那一項。有捲時
  /// 傳回 true（照常走的交給原本的走法）。
  bool _revealFocus(FocusNode current, {required bool up}) {
    if (_revealing || !_scroll.hasClients || !current.ancestors.contains(_listFocus)) return false;
    final stops = _stops();
    if (stops.isEmpty || (up ? stops.first : stops.last) != current) return false;
    final position = _scroll.position;
    final room = up ? position.maxScrollExtent - position.pixels : position.pixels - position.minScrollExtent;
    if (room < 1) return false;
    final step = math.min(room, position.viewportDimension * 0.8);
    final from = current.rect;
    _revealing = true;
    position.jumpTo(position.pixels + (up ? step : -step));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _revealing = false;
      if (!mounted) return;
      final after = _stops();
      // 捲過之後原本那一項移到哪裡：照它新的位置找緊接著的那一項。
      final moved = current.context?.mounted ?? false ? current.rect : from.shift(Offset(0, up ? step : -step));
      final next = up
          ? after.lastWhere((node) => node != current && node.rect.bottom <= moved.top + 1, orElse: () => current)
          : after.firstWhere((node) => node != current && node.rect.top >= moved.bottom - 1, orElse: () => current);
      if (next == current) {
        // 捲了還是沒有新的項目：照原本的走法走出清單。
        up ? current.previousFocus() : current.nextFocus();
        return;
      }
      next.requestFocus();
      final context = next.context;
      if (context != null) Scrollable.ensureVisible(context);
    });
    return true;
  }

  /// 送進 CLI（CLI 空閒時直接送出與 ⚡ 插入）、還沒出現在紀錄裡的訊息（`.chat-pending`，上面隔 [top]）：
  /// 一則一則照你的訊息排（`.chat-list` 的間距加上 `.chat-user` 的 14）。直接送出寫「已发送」，⚡ 插入依當下進度寫插入狀態。
  Widget _pending(BuildContext context, {required double top}) {
    final px = _cssPx;
    final steerMeta = widget.feed.timeline.open != null
        ? '插入当前回合 · 这一步做完就插入'
        : widget.live
        ? '插入当前回合 · 正在写回复，写完还没插入就作为新的一轮发送'
        : '插入当前回合 · 正在送出';
    final gap = (UiScale.mobileOf(context) ? 10 : 12) + 14;
    return Padding(
      padding: EdgeInsets.only(top: top),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (index, steer) in widget.pendingInserts.indexed)
            Padding(
              key: ValueKey('steer:${steer.id}'),
              padding: EdgeInsets.only(top: index == 0 ? 0 : gap * px),
              child: _FadeIn(
                child: _UserBubble(
                  item: UserItem(
                    key: 'steer:${steer.id}',
                    text: steer.text,
                    queued: steer.kind == PendingSendKind.steer,
                  ),
                  images: null,
                  lines: 6,
                  pending: switch (steer.kind) {
                    PendingSendKind.steer => steerMeta,
                    PendingSendKind.sent => '已发送',
                  },
                  pendingIcon: switch (steer.kind) {
                    PendingSendKind.steer => TapIcon.zap,
                    PendingSendKind.sent => TapIcon.check,
                  },
                  pendingBrand: steer.kind == PendingSendKind.steer,
                  open: _clamps.contains('steer:${steer.id}'),
                  onToggle: () => _toggle(context, () {
                    if (!_clamps.remove('steer:${steer.id}')) _clamps.add('steer:${steer.id}');
                  }),
                ),
              ),
            ),
        ],
      ),
    );
  }

  // ── 空白處的浮水印（網頁端 Conversation 的 has-room 與 styles.css 的 `.chat.has-room .chat-pane::before`）：對話的內容沒
  // 蓋到右下角那一塊時，淡淡地畫一隻吉祥物，壓在內容後面、點得穿。 ──
  var _room = false;
  var _roomQueued = false;

  /// 清單底下的留白（`.chat-scroll` 的下內距）與這一次是不是「还没有对话」：量內容的底時扣掉。
  var _roomPad = 0.0;
  var _roomEmpty = false;

  /// 等你的卡片（網頁端在清單外面，量內容的底時不算它）。
  final _footerKey = GlobalKey(debugLabel: 'chat-footer');

  /// ⚡ 待插入的那一塊（連同上面的間距；網頁端的 `.chat-pending` 也在清單外面，量內容的底時不算它）。
  final _pendingKey = GlobalKey(debugLabel: 'chat-pending');

  /// 這一格畫完量一次（內容長高、視窗變矮時也重量，一格最多一次）。
  void _queueRoom() {
    if (_roomQueued) return;
    _roomQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _roomQueued = false;
      if (!mounted) return;
      final room = _measureRoom();
      if (room != _room) setState(() => _room = room);
    });
  }

  /// 捲不起來、內容的底到對話區底還剩 160 以上（網頁端的 WATERMARK_ROOM）才畫。內容的底照網頁端量的 `.chat-list`
  /// （或「还没有对话」那一段）：不含清單底下的留白、待插入的那一塊、等你的卡片與說明的下外距。
  bool _measureRoom() {
    final list = _listBox;
    final pane = _paneKey.currentContext?.findRenderObject();
    if (list == null || pane is! RenderBox || !pane.hasSize || !_scroll.hasClients) return false;
    if (!_scroll.position.hasContentDimensions || _scroll.position.maxScrollExtent > 1) return false;
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final footer = _footerKey.currentContext?.findRenderObject();
    final card = footer is RenderBox && footer.hasSize ? footer.size.height + (_roomEmpty ? 0 : 14) : 0.0;
    final pending = _pendingKey.currentContext?.findRenderObject();
    final steers = pending is RenderBox && pending.hasSize ? pending.size.height : 0.0;
    final bottom = list.size.height - _roomPad - card - steers - (_roomEmpty ? 48 * px : 0);
    return pane.size.height - bottom >= 160 * px;
  }

  /// 浮水印（右下角：離右 28、離底 64，128×80；手機離右 16、104×65）：淺色透明度 0.1、深色 0.12；設定關掉「像素小图」時
  /// 不畫（回傳 null，避免把非 Positioned 的 SizedBox.shrink() 放進 Stack 造成寬度坍縮）。圖照會話的 CLI（Claude Code 是小螃蟹）。
  Widget? _mark(BuildContext context) {
    if (!ViewPrefs.mascotsOf(context)) return null;
    final mobile = UiScale.mobileOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final width = (mobile ? 104 : 128) * px;
    final height = (mobile ? 65 : 80) * px;
    final mascot = Mascot.named((cliOf(widget.agent) ?? cliOf('claude'))?.mascot);
    return Positioned(
      right: (mobile ? 16 : 28) * px,
      bottom: 64 * px,
      width: width,
      height: height,
      child: IgnorePointer(
        child: ExcludeSemantics(
          child: Opacity(
            opacity: TapTheme.of(context).dark ? 0.12 : 0.1,
            child: MascotView(mascot, width: width, height: height, fit: BoxFit.contain),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ChatText.fromPrefs(context, child: Builder(builder: _build));

  void _pointerEnd(int pointer) {
    _quoteDelegate.pointerEnd(pointer);
    if (_quoteDelegate.hasPressedPointer) return;
    // 桌面平台上，若滑鼠按住子元件的 GestureDetector 超過 kPressTimeout（100ms）才放開，
    // 外層 SelectableRegion 被淘汰時不會將狀態切回 finalized，亦不會清除 onTapDown 留下的單點錨點，
    // 後續捲動滾輪就會把單點錨點拉成大段選取。所有指標放開後若仍停在 changing，主動收尾並清除殘留單點。
    scheduleMicrotask(() {
      if (!mounted || _quoteDelegate.hasPressedPointer || !_selecting) return;
      final collapsed = _quoteDelegate.value.status == SelectionStatus.collapsed;
      _selectionStatus(false);
      if (collapsed) _selectionArea.currentState?.selectableRegion.clearSelection();
    });
  }

  /// 縮影不擋住底下的對話，按下時選取區也收到、留下一個單點錨點（滑鼠與電腦系統的觸控螢幕）：拖動縮影前先清掉，不然翻走的
  /// 內容會被那個錨點拉成一大段選取。按在文字旁邊的空白時狀態仍是「沒有選取」，錨點一樣留著，所以只有真的選好的一段不動。
  void _dropPoint() {
    if (_quoteDelegate.value.status == SelectionStatus.uncollapsed) return;
    _selectionArea.currentState?.selectableRegion.clearSelection();
  }

  // 審批、提問或待插入訊息可能比第一筆對話紀錄更早抵達。兩種清單沿用同一份選字手勢與引用工具列。
  Widget _selectableList(Widget child) => Listener(
    behavior: HitTestBehavior.translucent,
    onPointerDown: (event) => _quoteDelegate.pointerDown(event.pointer, event.kind),
    onPointerUp: (event) => _pointerEnd(event.pointer),
    onPointerCancel: (event) => _pointerEnd(event.pointer),
    child: SelectionArea(
      key: _selectionArea,
      focusNode: _selectionFocus,
      child: _SelectionWatch(
        onChange: _selectionStatus,
        child: SelectionContainer(
          delegate: _quoteDelegate,
          child: KeyedSubtree(
            key: _quoteKey,
            child: QuoteCodeScope(
              registry: _quoteCode,
              child: SelectionContainer.disabled(child: child),
            ),
          ),
        ),
      ),
    ),
  );

  Widget? _quoteOverlay() {
    final quote = _quote;
    if (quote == null) return null;
    return Positioned.fill(
      child: TapRegion(
        groupId: SelectableRegion,
        child: QuoteBar(
          place: quote.place,
          onCopy: _quoteCopy,
          onQuote: widget.onQuote == null ? null : () => _quoteAction(widget.onQuote),
          onAside: widget.onAside == null ? null : () => _quoteAction(widget.onAside),
        ),
      ),
    );
  }

  Widget _build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final feed = widget.feed;
    // 沒有可以畫的項目（還沒有紀錄，或回到第一輪之前、整段都藏起來了）：寫「还没有对话」（網頁端照畫的項目判斷）。
    // 團隊頁的分頁挑完是空的：有照時間插入的項目、前面也沒有更早的紀錄時照常畫它們（放在最上面）。
    final shownEmpty = feed.loaded && feed.events.length > 0 && _shownOf(feed.timeline).isEmpty;
    final hasOnlyInserts = widget.insertsOnly && widget.inserts.isNotEmpty;
    if (!feed.loaded ||
        (!hasOnlyInserts && feed.events.length == 0) ||
        (shownEmpty && (widget.inserts.isEmpty || (feed.more && !widget.insertsOnly)))) {
      // 沒有畫得出來的（團隊頁的分頁挑完是空的、讀到的都是頁面不顯示的紀錄）、前面還有更早的紀錄：留著「读取更早的内容」，
      // 排版完照一般的自動往前讀接著讀（這一頁的提問可能都在更早的地方，[_fillOlder]）。
      final olderRow = !widget.insertsOnly && (feed.more || feed.older);
      final initialPrompt = widget.pendingInitialPrompt?.trim() ?? '';
      final showOptimisticStartup =
          initialPrompt.isNotEmpty &&
          widget.running &&
          !widget.insertsOnly &&
          widget.rewound == null &&
          widget.select == null &&
          !olderRow &&
          feed.timeline.items.isEmpty;
      _queueFill();
      final text = !feed.loaded
          ? '正在读取对话记录…'
          : (shownEmpty || widget.insertsOnly) && widget.emptyText != null
          ? widget.emptyText!
          : feed.reason == 'unbound'
          ? '${agentName(widget.agent)} 要到第一轮开始才会写下对话记录。在下面发送第一条消息后，对话会显示在这里。'
          : '还没有对话。在下面输入第一条消息，${agentName(widget.agent)} 的回复会显示在这里。';
      final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
      // `.chat-empty`：上下 48（固定的 CSS 像素，滑鼠操作時乘 desktopPx）、最寬 30em、置中；等你的卡片（例如啟動時問要不要
      // 信任資料夾）照樣接在下面。若有剛送出的首條排隊訊息，改於頂部直接呈現標準使用者氣泡與啟動階段進度卡。
      final Widget empty = showOptimisticStartup
          ? () {
              final imagePills = [
                for (final p in pillsOf(initialPrompt))
                  if (p.image) p,
              ];
              var optimisticText = initialPrompt;
              for (var i = imagePills.length - 1; i >= 0; i--) {
                final pill = imagePills[i];
                optimisticText = withoutRange(optimisticText, pill.from, pill.to);
              }
              optimisticText = optimisticText.trim();
              final optimisticImages = imagePills.isEmpty
                  ? null
                  : _images([
                      for (final (i, p) in imagePills.indexed) ChatImageRef(uuid: '', tool: 'init:$i', file: p.path),
                    ], end: true);
              return Column(
                key: const ValueKey('optimistic-startup'),
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _UserBubble(
                    item: UserItem(key: 'initial-prompt', text: optimisticText),
                    images: optimisticImages,
                    open: _clamps.contains('initial-prompt'),
                    onToggle: () => _toggle(context, () {
                      if (!_clamps.remove('initial-prompt')) _clamps.add('initial-prompt');
                    }),
                  ),
                  SizedBox(height: (UiScale.mobileOf(context) ? 10 : 12) * _cssPx),
                  _StartupStageCard(
                    agent: widget.agent,
                    connecting: widget.startupConnecting,
                    startupPrompt: widget.startupPrompt,
                    trusting: widget.startupTrusting,
                    onTerminal: widget.onStartupTerminal,
                    onTrust: widget.onStartupTrust,
                  ),
                ],
              );
            }()
          : Padding(
              padding: EdgeInsets.symmetric(vertical: 48 * _cssPx),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 30 * 12.0714),
                  child: Text(
                    text,
                    textAlign: TextAlign.center,
                    style: TapText.sans(12.0714, height: 20.5214, color: c.mutedFg),
                  ),
                ),
              ),
            );
      final footer = widget.footer;
      final pendingEmpty = feed.loaded && widget.pendingInserts.isNotEmpty;
      final emptyInserts = feed.loaded
          ? ([
              for (final item in widget.inserts)
                if (item.showWhenEmpty) item,
            ]..sort((a, b) => a.at.compareTo(b.at)))
          : const <ChatInsert>[];
      _roomEmpty = true;
      widget.petStage?.setJumpShown(this, false);
      _queueRoom();
      // 僅在統籌分頁被濾空（shownEmpty）或統籌頁共用膠囊啟用時，於空狀態疊加共用膠囊與工作小卡；一般會話零事件時維持原狀。
      final showEmptyShared = shownEmpty || (feed.loaded && widget.livePillKey != null);
      final timeline = feed.timeline;
      final sharedLive = showEmptyShared && _sessionLive(timeline);
      final showEmptyLivePill = sharedLive && !widget.compactLiveDock;
      final teamPill = !showEmptyShared || sharedLive ? null : widget.teamPill;
      final background = showEmptyShared && teamPill == null && !sharedLive && widget.running && !widget.pending
          ? widget.shells
          : null;
      final emptyInBar = showEmptyLivePill || background != null || teamPill != null;
      _hasBottomOverlay = emptyInBar;
      final dock = showEmptyShared ? workDockOf(timeline, live: sharedLive, turnTasks: _turnTasks) : null;
      final barBottom = _barBottomFor(context, hasDock: dock != null);
      final emptyStack = Stack(
        key: _paneKey,
        clipBehavior: Clip.none,
        children: [
          if (_room && dock == null && footer == null && !widget.pending) ?_mark(context),
          Positioned.fill(
            child: NotificationListener<ScrollMetricsNotification>(
              onNotification: (_) {
                _queueRoom();
                return false;
              },
              child: _selectableList(
                Align(
                  alignment: Alignment.topCenter,
                  child: LayoutBuilder(
                    builder: (context, box) {
                      final padding = _listPadding(
                        context,
                        box.maxWidth,
                        hasBottomPill: emptyInBar,
                        reserveSearchWhenEmpty: emptyInserts.isEmpty,
                      );
                      _roomPad = padding.bottom;
                      return ChatPane(
                        width: box.maxWidth / px,
                        child: ChatScrollHold(
                          hold: _hold,
                          child: ListView(
                            key: _listKey,
                            controller: _scroll,
                            reverse: true,
                            shrinkWrap: true,
                            padding: padding,
                            children: [
                              // 等你的卡片（例如啟動時問要不要信任資料夾）直接接在「还没有对话」下面：網頁端兩個都是一般的區塊，
                              // 說明的下外距 48 跟卡片的上外距 14 合併成 48，不再多隔 14。
                              // ⚡ 送進 CLI 的訊息（讀完紀錄才畫）在說明與卡片之間：上外距 14 跟說明的下外距 48 合併成 48，卡片仍
                              // 跟它隔 14。
                              if (footer != null)
                                Padding(
                                  padding: EdgeInsets.only(top: pendingEmpty ? 14 : 0),
                                  child: ScrollSelectionScope(
                                    delegate: _quoteDelegate,
                                    child: KeyedSubtree(key: _footerKey, child: footer),
                                  ),
                                ),
                              if (pendingEmpty)
                                ScrollSelectionScope(
                                  delegate: _quoteDelegate,
                                  child: KeyedSubtree(key: _pendingKey, child: _pending(context, top: 0)),
                                ),
                              for (final insert in emptyInserts.reversed)
                                Padding(
                                  padding: EdgeInsets.only(bottom: 10 * px),
                                  child: ScrollSelectionScope(
                                    delegate: _quoteDelegate,
                                    child: KeyedSubtree(
                                      key: ValueKey('empty-insert:${insert.key}'),
                                      child: Builder(builder: insert.builder),
                                    ),
                                  ),
                                ),
                              ScrollSelectionScope(delegate: _quoteDelegate, child: empty),
                              if (olderRow)
                                ScrollSelectionScope(
                                  delegate: _quoteDelegate,
                                  child: _Older(loading: feed.older, failed: _olderFailed, onTap: _tapOlder),
                                ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
          ..._pillOverlays(
            context,
            timeline: timeline,
            sharedLive: showEmptyLivePill,
            teamPill: teamPill,
            background: background,
            barBottom: barBottom,
          ),
          ?_quoteOverlay(),
        ],
      );
      _dockDedupActive = false;
      _reportDockShown(dock != null);
      if (dock == null) return emptyStack;
      return Column(
        children: [
          Expanded(
            child: SizedBox(width: double.infinity, child: emptyStack),
          ),
          _workDock(dock),
        ],
      );
    }
    _roomEmpty = false;
    widget.petStage?.setJumpShown(this, _away.value.away);
    final live = _live(feed.timeline);
    final items = _items = _shownOf(feed.timeline);
    // 一項屬於哪一輪（子代理卡片對不上紀錄時照它算狀態）：在最後一個收尾列之前的是已經收尾的。
    _lastTurn = items.lastIndexWhere((item) => item is TurnItem);
    final ongoing = _ongoingSteps = ongoingStepsRound(items, live: live);
    if (!live) {
      _suppressedStepsRound = null;
      _suppressedStepsAnchor = null;
    } else if (_suppressedStepsRound != null && _suppressedStepsRound != ongoing.roundKey) {
      final anchorStillInRound =
          _suppressedStepsRound == 'head' &&
          _suppressedStepsAnchor != null &&
          items.skip(ongoing.roundStart).any((item) => item.key == _suppressedStepsAnchor);
      if (anchorStillInRound) {
        _suppressedStepsRound = ongoing.roundKey;
      } else {
        _suppressedStepsRound = null;
        _suppressedStepsAnchor = null;
      }
    }
    final autoStepsSuppressed = _autoStepsSuppressed =
        live && _suppressedStepsRound != null && _suppressedStepsRound == ongoing.roundKey;
    final autoOpenStepsKey = _autoOpenStepsKey =
        widget.stepsOpen && !autoStepsSuppressed && ongoing.activeStepsIndex >= 0
        ? items[ongoing.activeStepsIndex].key
        : null;
    if (_showAllSteps.isNotEmpty) {
      _showAllSteps.removeWhere((key) => !(_steps[key] ?? (key == autoOpenStepsKey)));
    }
    // 最新一則回覆的收尾列（分叉只放在這裡）：後面已經有新的提問、命令或這一輪的過程就沒有。
    _latestTurn = null;
    for (var index = items.length - 1; index >= 0; index--) {
      final item = items[index];
      if (item is TurnItem) _latestTurn = item.key;
      if (item is! NoticeItem && item is! ErrorItem) break;
    }
    // 清單裡第一個收尾列：它那一輪的提問可能還在前面沒讀進來。
    _firstTurn = items.whereType<TurnItem>().firstOrNull?.key;
    _agents = {
      for (final agent in feed.subagents)
        if (agent.toolUseId != null) agent.toolUseId!: agent,
    };
    // 這一輪還在進行（網頁端的 `live`，上面算過）：最後一輪的過程不收起、工作中的膠囊、最後一段步驟的轉圈與最新的一組命令。
    final folds = _folds = workFoldsFrom(_folds, items, live);
    final units = _units = _unitsOf(items, folds.folds);
    _indexOf
      ..clear()
      ..addAll({for (final (index, unit) in units.indexed) unit.key: index});
    final lastStepsIndex = items.lastIndexWhere((item) => item is StepsItem);
    final lastAssistantIndex = items.lastIndexWhere((item) => item is AssistantItem);
    final older = !widget.insertsOnly && (feed.more || feed.older);
    // 搜尋中：照現在的內容重算符合處；目前這一處還在就留著（內容更新時不跳走），不在了就取原本位置附近的一處。
    ChatFind? find;
    if (_query.isNotEmpty) {
      final hits = _hits = _findHits(units, items);
      final current = _current;
      if (current != null) {
        final at = hits.indexWhere((hit) => hit.block == current.block && hit.nth == current.nth);
        if (at >= 0) {
          _currentAt = at;
        } else if (hits.isEmpty) {
          _current = null;
        } else {
          _currentAt = _currentAt.clamp(0, hits.length - 1);
          _current = (block: hits[_currentAt].block, nth: hits[_currentAt].nth);
        }
      }
      find = ChatFind(
        query: _query,
        block: _current?.block,
        nth: _current?.nth ?? 0,
        target: _target,
        markdownCount: _markdownCount,
      );
      if (_seek) WidgetsBinding.instance.addPostFrameCallback((_) => _seekNearest());
    }
    _unitOfItem.clear();
    for (final (index, unit) in units.indexed) {
      // 插入的項目也能跳過去（[StepTarget] 的 item 寫 `insert:<鍵>`，團隊頁點成員定位到他的卡片）。
      if (unit.insert != null) _unitOfItem[unit.key] = index;
      for (var at = unit.start; at < unit.end; at++) {
        _unitOfItem[items[at].key] = index;
      }
    }
    // 跳轉點：每一輪的提問；畫好之後算讀到哪一輪。正在往前讀到某一輪時，讀進來之後再看讀到了沒有。
    _prompts = railPrompts(items);
    _readingIndex = ReadingIndex(_prompts.map((prompt) => _unitOfItem[prompt.key]!));
    _pinTurns = _pinTurnsOf(items);
    // 內容或大綱更新時仍同步資料；純捲動只在讀到的輪次改變時通知刻度。
    _railDirty = true;
    _queueReading();
    if (_reaching != null) WidgetsBinding.instance.addPostFrameCallback((_) => _stepReach());
    // 「全部记录」正在往前讀到那一處：讀進來之後（或內容變了）再找一次。
    if (_locating != null) WidgetsBinding.instance.addPostFrameCallback((_) => _stepLocate());
    // 內容沒填滿一屏、離頂端不遠：排版完接著往前讀。
    _queueFill();
    // 清單是反過來排的：第 0 個在最下面。等你的卡片在最下面，接著是最後一項，最上面是「读取更早的内容」。
    // 內容不滿一頁時跟網頁端一樣從上面排起（shrinkWrap 讓清單只有內容那麼高，再靠上放）；滿了就從底部排起，
    // 新內容進來時停在最新的地方。
    final footer = widget.footer;
    final lead = (footer == null ? 0 : 1) + (widget.pendingInserts.isEmpty ? 0 : 1);
    final timeline = feed.timeline;
    final sharedLive = _sessionLive(timeline);
    // 手機端合併 LivePill 進 WorkDock 時抑制底部重複懸浮膠囊。
    final showLivePill = sharedLive && !widget.compactLiveDock;
    // 「回到最新」：往上翻閱時出現。工作中時跟膠囊排在同一列的右邊（`.chat-live-bar`），不然在右下角。
    // 只剩後台命令在跑的膠囊（網頁端：不在進行這一輪、會話在跑、不在等你、有後台命令）。
    // 統籌頁的團隊工作膠囊：同一個位置，優先於「后台在跑」；兩分頁皆照 sharedLive 判斷。
    final teamPill = sharedLive ? null : widget.teamPill;
    final background = teamPill == null && !sharedLive && widget.running && !widget.pending ? widget.shells : null;
    // 「回到最新」跟膠囊排在同一列時 32 見方（`.chat-live-bar > .jump-button`），不然 34；固定的 CSS 像素，滑鼠操作時乘
    // desktopPx。
    final inBar = showLivePill || background != null || teamPill != null;
    _hasBottomOverlay = inBar;
    // 氣泡、回覆可以長按選字、拷貝（網頁端的字本來就能選；按鈕的字不選，見各按鈕的 excludeSemantics）。
    final list = MouseRegion(
      opaque: false,
      onExit: (_) => _hoverTurn.value = null,
      child: _selectableList(
        Align(
          alignment: Alignment.topCenter,
          child: LayoutBuilder(
            builder: (context, box) => ChatPane(
              width: box.maxWidth / (UiScale.touchOf(context) ? 1 : desktopPx),
              child: _list(
                context,
                box,
                lead,
                units,
                older,
                footer,
                items,
                lastStepsIndex,
                lastAssistantIndex,
                live,
                inBar,
              ),
            ),
          ),
        ),
      ),
    );
    // 捲動狀態只更新浮動按鈕，避免首拖與跨過門檻時重算整段對話。
    final jump = ValueListenableBuilder(
      valueListenable: _away,
      builder: (context, reading, _) => JumpButton(
        shown: reading.away,
        unread: reading.away && feed.events.contentCursor != null && feed.events.contentCursor != reading.read,
        onTap: _toLatest,
        size: inBar ? 32 : 34,
        px: _cssPx,
      ),
    );
    final touch = UiScale.touchOf(context);
    final mobile = UiScale.mobileOf(context);
    // 搜尋圓鈕（`.chat-find-open`）：對話區的右上角（見下面有目標那一行時放在哪）。
    final findButton = widget.search && !_findOpen && items.isNotEmpty
        ? _belowPin(
            top: touch ? 8 : 10 * desktopPx,
            right: touch ? 10 : 14 * desktopPx,
            // 會話區夠寬時碰不到對話欄，不必讓開。
            onlyNarrow: true,
            // Tab 的順序排在目标那一行後面、對話清單前面（網頁端 `.chat-find-anchor` 在 `.chat-list` 前面）。
            child: FocusTraversalOrder(
              order: const NumericFocusOrder(1),
              child: ListenableBuilder(
                listenable: Listenable.merge([_scrolling, _resting, _pinBottom]),
                builder: (context, _) =>
                    ChatSearchButton(hidden: _aside(mobile), scrolling: _inMotion, onTap: _openFind),
              ),
            ),
          )
        : null;
    // 輸入卡上方的工作小卡：任務進度與派出去的工作。正在執行的動作寫在對話最後那一行，這裡不再寫一次。
    final dock = workDockOf(timeline, live: sharedLive, turnTasks: _turnTasks);
    _reportDockShown(dock != null);
    final px = touch ? 1.0 : desktopPx;
    final barBottom = _barBottomFor(context, hasDock: dock != null);
    _queueRoom();
    // 搜尋圓鈕（有順序的）排第一，其餘的照位置排（OrderedTraversalPolicy 先排有順序的）。
    Widget pane({required bool withFind}) => FocusTraversalGroup(
      policy: OrderedTraversalPolicy(),
      child: Stack(
        key: _paneKey,
        clipBehavior: Clip.none,
        children: [
          if (_room && dock == null && footer == null && !widget.pending) ?_mark(context),
          Positioned.fill(
            // 捲動中搜尋圓鈕淡出（`.chat.is-scrolling .chat-find-open`）。
            child: NotificationListener<ScrollMetricsNotification>(
              // 內容變高、變矮（捲得起來了沒有）：重量右下角還空不空。
              onNotification: (_) {
                _queueRoom();
                _queueReading();
                return false;
              },
              child: NotificationListener<ScrollNotification>(
                onNotification: (notification) {
                  if (notification.depth == 0) {
                    final scrolling = switch (notification) {
                      ScrollStartNotification() => true,
                      ScrollEndNotification() => false,
                      _ => _wantScrolling,
                    };
                    if (scrolling != _wantScrolling) _setScrolling(scrolling);
                  }
                  _noteMotion(notification);
                  // 捲動時工具列跟著選取範圍走；跳轉點跟著讀到的那一輪。
                  if (_quote != null && notification is ScrollUpdateNotification) _selectionMoved();
                  if (notification.depth == 0 && notification is ScrollUpdateNotification) _queueReading();
                  return false;
                },
                child: ChatFindScope(
                  find: find,
                  child: LayoutBuilder(
                    builder: (context, box) {
                      _paneNarrow = touch || _narrow(context, box.maxWidth);
                      return QuestionPin(
                        anchor: _anchor,
                        turns: _pinTurns,
                        stick: _pinStick(context),
                        height: _pinHeight(context),
                        gap: _pinGap(context, box.maxWidth),
                        unit: px,
                        color: _pageColor(context),
                        bottom: _pinBottom,
                        pin: _pinned,
                        list: list,
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
          if (withFind) ?findButton,
          _belowPin(
            top: (widget.linkPillShown ? 64 : 8) * px,
            left: ((withFind && findButton != null) ? 56 : 12) * px,
            right: ((withFind && findButton != null) ? 56 : 12) * px,
            child: ValueListenableBuilder<_CollapseTarget?>(
              valueListenable: _collapseTarget,
              builder: (context, target, _) => target == null
                  ? const SizedBox.shrink()
                  : _CollapseBar(
                      target: target,
                      onTap: () => _collapseAtTop(target),
                      onAll: _openFolds.length > 1 ? () => _collapseAtTop(target, all: true) : null,
                      px: px,
                    ),
            ),
          ),
          // 工作中的膠囊、後台命令膠囊與團隊工作膠囊：統籌兩分頁共用同一套判斷與實例。
          ..._pillOverlays(
            context,
            timeline: timeline,
            sharedLive: showLivePill,
            teamPill: teamPill,
            background: background,
            barBottom: barBottom,
          ),
          // 工作中、只剩後台命令在跑時：電腦版排在膠囊那一列的右邊（那一列左右留 16）；手機版上移至膠囊與像素寵物上方一列，
          // 避免往上翻閱時寵物為讓出右側按鈕而突兀跳到膠囊左邊。不在工作時在右下角（電腦離右 26、離底 12，手機版 16、10）。
          Positioned(
            right: (inBar || mobile ? 16 : 26) * px,
            bottom: inBar ? (mobile ? barBottom + 46 * px : barBottom) : (mobile ? 10 : 12) * px,
            child: TouchHitPad(
              minWidth: touch ? 40 : 0,
              minHeight: touch ? 40 : 0,
              child: KeyedSubtree(key: widget.petStage?.jumpKey, child: jump),
            ),
          ),
          // 待處理審批／提問卡捲出畫面時，於底部拇指熱區懸浮提示膠囊（不佔頂部流式槽避免跳屏，亦不被 AwayCard 遮蔽）。
          if (footer != null)
            Positioned(
              left: 16 * px,
              right: 60 * px,
              bottom: inBar ? barBottom + (mobile ? 46 : 44) * px : (mobile ? 10 : 12) * px,
              child: ValueListenableBuilder<bool>(
                valueListenable: _waitingOffscreen,
                builder: (context, offscreen, _) => !offscreen
                    ? const SizedBox.shrink()
                    : Align(
                        alignment: Alignment.centerLeft,
                        child: _WaitingReturnBar(
                          label: widget.pendingApprovalLabel,
                          count: widget.pendingApprovalCount,
                          onTap: _toLatest,
                          px: px,
                        ),
                      ),
              ),
            ),
          // 右緣的對話縮影：電腦一直在（滑過看是哪一輪、拖動翻頁、打開提問清單，疊在膠囊與「回到最新」上面），觸控只在捲動時出現。
          // 對話太短時自己不畫。
          if (_prompts.isNotEmpty && !touch && ChatColumn.of(context) != null)
            Positioned.fill(
              child: LayoutBuilder(
                builder: (context, box) => DeskTurnRail(
                  source: _minimap,
                  room: columnInset(box.maxWidth, ChatColumn.of(context), least: 32 * px),
                  onJump: _jumpRow,
                  onJumpTo: _jumpTo,
                  onOlder: _listOlder,
                  detail: _railDetail,
                ),
              ),
            )
          else if (_prompts.isNotEmpty && touch)
            Positioned.fill(
              child: Builder(
                builder: (context) {
                  double? bottomReserved;
                  if (mobile) {
                    final extraScale = math.max(
                      0.0,
                      (MediaQuery.textScalerOf(context).scale(16.8) - 16.8).ceilToDouble(),
                    );
                    bottomReserved = (inBar ? math.max(0.0, barBottom) + 94.0 : 56.0) + extraScale;
                  }
                  return TouchMinimap(
                    source: _minimap,
                    scrolling: _scrolling,
                    onHold: _dropPoint,
                    onOpenOutline: mobile && widget.showTurnOutlinePill && !_findOpen ? _openRail : null,
                    bottomReserved: bottomReserved,
                  );
                },
              ),
            ),
          // 選字的工具列疊在膠囊、回到最新、像素寵物上面；點了不讓選取區失去焦點（網頁版點選取區外面會取消選取）。
          ?_quoteOverlay(),
        ],
      ),
    );
    final header = widget.header;
    final work = dock == null ? null : _workDock(dock);
    // 離開摘要獨立於對話清單上方，避免遮擋對話首行；待處理提示條改為底部懸浮膠囊不再佔用頂部槽位。
    final Widget? topBanner = switch (widget.away) {
      final away? => Padding(
        padding: EdgeInsets.fromLTRB(12 * px, 8 * px, 12 * px, 4 * px),
        child: Center(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: 560 * px),
            child: AwayCard(
              key: ValueKey(away.summary.since),
              summary: away.summary,
              state: away.state,
              pendingApprovals: widget.pendingApprovalCount,
              errors: _awayErrorCount(away.summary.since),
              onJump: (key) {
                _jumpTo(key);
                away.onClose();
              },
              onClose: away.onClose,
            ),
          ),
        ),
      ),
      null => null,
    };
    if (!_findOpen) {
      if (header == null && work == null && topBanner == null) return pane(withFind: true);
      // 對話上方有目標那一行：觸控時搜尋圓鈕放在目標那一行下面（網頁端的圓鈕照整個對話區 `.chat` 定位，手機上被目標那一行
      // 蓋住、看不到，是網頁端的錯）。電腦（滑鼠）上會話區夠寬時，目標那一行置中、跟對話欄同寬，碰不到圓鈕：圓鈕照網頁端
      // 在整個對話區的右上角，跟目標那一行同一高；會話區窄（對話欄碰到圓鈕，清單上面留 46）時一樣放在下面。工作小卡接在
      // 對話的最下面。
      if (touch) {
        return Column(
          children: [
            ?header,
            ?topBanner,
            Expanded(
              child: SizedBox(width: double.infinity, child: pane(withFind: true)),
            ),
            ?work,
          ],
        );
      }
      return LayoutBuilder(
        builder: (context, box) {
          final lifted = header != null && widget.away == null && findButton != null && !_narrow(context, box.maxWidth);
          // Tab 的順序：目标那一行、搜尋圓鈕（跟目标同一高、在右上角），再到對話清單與工作小卡。
          return FocusTraversalGroup(
            policy: OrderedTraversalPolicy(),
            child: Stack(
              children: [
                Positioned.fill(
                  child: Column(
                    children: [
                      if (header != null) FocusTraversalOrder(order: const NumericFocusOrder(0), child: header),
                      ?topBanner,
                      Expanded(
                        child: SizedBox(
                          width: double.infinity,
                          child: pane(withFind: !lifted),
                        ),
                      ),
                      ?work,
                    ],
                  ),
                ),
                if (lifted) findButton,
              ],
            ),
          );
        },
      );
    }
    final total = _hits.length;
    final results = _found?.results;
    return Column(
      children: [
        ChatSearchBar(
          controller: _findInput,
          focus: _findFocus,
          count: _all
              ? results != null && !results.busy && results.total > 0
                    ? _selected != null
                          ? '${_selected! + 1} / ${results.hits.length}'
                          : '${results.total} 处'
                    : ''
              : _query.isEmpty
              ? ''
              : total == 0
              ? '无结果'
              : _current == null
              ? ''
              : '${total - _currentAt} / $total',
          canMove: _all ? (results?.hits.isNotEmpty ?? false) : total > 0,
          // 還有更早的紀錄沒讀進來：說明只搜了讀進來的，旁邊接著讀（字改過、還沒送出時不顯示）。
          note: !_all && feed.more && _query.isNotEmpty && _findInput.text.trim() == _sent
              ? (total > 0 ? '只搜索了已加载的记录' : '已加载的记录中没有找到')
              : null,
          loadingOlder: feed.older,
          onSubmit: _submitFind,
          onMove: _moveFind,
          onClose: _closeFind,
          onOlder: feed.loadOlder,
          remote: _remote != null,
          all: _all,
          onScope: _scope,
          found: _found,
          selected: _selected,
          locatingAt: _locatingAt,
          lost: _lost,
          onPick: _locate,
        ),
        ?header,
        ?topBanner,
        Expanded(child: pane(withFind: true)),
        ?work,
      ],
    );
  }

  void _reportDockShown(bool shown) {
    if (_reportedDockShown == shown) return;
    _reportedDockShown = shown;
    final cb = widget.onWorkDockShown;
    if (cb != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _reportedDockShown == shown) cb(shown);
      });
    }
  }

  /// 工作膠囊那一列（`.chat-live-bar`）離對話區底部的距離。
  double _barBottomFor(BuildContext context, {required bool hasDock}) {
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    return widget.peek
        ? 8 * px
        : hasDock
        ? 2 * px
        : UiScale.mobileOf(context)
        ? -4 * px
        : -8 * px;
  }

  /// 對話區底部的工作膠囊、後台命令膠囊與團隊工作膠囊（空狀態與有內容的對話共用同一份實作）。
  /// 工作膠囊內容固定、不隨捲動位置改變：依序顯示角色、模型（含思考強度與 Fast）、等待子代理時的「等待中」或壓縮上下文時的「压缩中」及用時。
  List<Widget> _pillOverlays(
    BuildContext context, {
    required Timeline timeline,
    required bool sharedLive,
    required Widget Function(double maxWidth)? teamPill,
    required List<BackgroundTask>? background,
    required double barBottom,
  }) {
    final status = timeline.status;
    final model = turnModel(status?.model);
    final pillStatus = widget.compacting
        ? '压缩中'
        : (widget.waiting != null || widget.reconnecting != null)
        ? '等待中'
        : null;
    return [
      if (sharedLive)
        Positioned(
          left: 16,
          right: 16,
          bottom: barBottom,
          child: LayoutBuilder(
            builder: (context, box) => Center(
              key: widget.petStage?.barKey,
              child: PetPill(
                stage: widget.petStage,
                child: LivePill(
                  key: widget.livePillKey,
                  // 同「后台在跑」與團隊工作膠囊：對話區扣掉兩側與「回到最新」圓鈕，避免長文案壓到按鈕。
                  maxWidth: math.max(0.0, box.maxWidth + 32 - 104),
                  agent: widget.agent,
                  status: pillStatus,
                  model: model,
                  effort: status?.effort == null ? null : (effortLabels[status!.effort] ?? status.effort),
                  fast: status?.speed == 'fast',
                  since: timeline.lastPromptAt,
                  elsewhereLabel: widget.liveElsewhereLabel,
                  onTap: widget.onLiveElsewhere ?? _toLatest,
                ),
              ),
            ),
          ),
        ),
      if (background case final tasks?)
        Positioned(
          left: 16,
          right: 16,
          bottom: barBottom,
          child: LayoutBuilder(
            builder: (context, box) => Center(
              child: BackgroundPill(
                key: widget.petStage?.backgroundKey,
                tasks: tasks,
                // `max-width: calc(100cqi - 104px)`：對話區扣掉兩側與「回到最新」的圓鈕。
                maxWidth: math.max(0.0, box.maxWidth + 32 - 104),
                paneWidth: box.maxWidth + 32,
                onInspectShell: widget.onInspectShell,
                onStopShell: widget.onStopShell,
                onStopAll: widget.onStopBackground,
              ),
            ),
          ),
        ),
      if (teamPill != null)
        Positioned(
          left: 16,
          right: 16,
          bottom: barBottom,
          child: LayoutBuilder(
            builder: (context, box) => Center(
              // 同「后台在跑」：對話區扣掉兩側與「回到最新」的圓鈕。寵物量的是膠囊本身（不是置中的那一整列）。
              child: KeyedSubtree(
                key: widget.petStage?.backgroundKey,
                child: teamPill(math.max(0.0, box.maxWidth + 32 - 104)),
              ),
            ),
          ),
        ),
    ];
  }

  /// 工作小卡（`.chat-tasks`）：跟輸入卡一樣寬、置中（`min(100% - 32px, var(--column))`，手機 `100% - 12px`）。
  Widget _workDock(WorkDockData data) => LayoutBuilder(
    builder: (context, box) {
      final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
      final width = UiScale.mobileOf(context)
          ? box.maxWidth - 12
          : math.min(box.maxWidth - 32 * px, ChatColumn.of(context) ?? double.infinity);
      return Center(
        child: SizedBox(
          width: math.max(0.0, width),
          child: WorkDock(
            key: widget.workDockKey,
            data: data,
            floats: widget.workDockFloats,
            pet: widget.workDockPet,
            dispatch: widget.workDockDispatch,
            collapsed: widget.workDockCollapsed,
            onCollapsedChanged: widget.onWorkDockCollapsedChanged,
          ),
        ),
      );
    },
  );

  /// 兩個單位之間的距離：清單的間距（`--list-gap`：手機版 10、電腦版 12），加上前一項的下外距與這一項的上外距（flex 裡的
  /// 外距不合併）。固定的 CSS 像素，滑鼠操作時乘 desktopPx。
  double _spacing(_Unit before, _Unit unit) =>
      math.max(0, (UiScale.mobileOf(context) ? 10 : 12) + _bottomMargin(before) + _topMargin(unit)) * _cssPx;

  /// 一個單位的上外距（CSS 像素）：每一輪從你的訊息開始，跟上一輪隔 44（手機 36；排第一的不隔，`:not(:first-child)`）；過程
  /// （步驟、思考、收起的過程）上下各靠近 5；收尾列往上靠（[_turnTop]）。
  double _topMargin(_Unit unit, {bool first = false}) => unit.insert != null
      ? (first ? 0 : unit.insert!.gap)
      : switch (unit.type) {
          ItemType.user || ItemType.command => first ? 0 : (UiScale.mobileOf(context) ? 26 : 32),
          ItemType.steps || ItemType.thought || ItemType.fabricated => -5,
          ItemType.turn => _turnTop(unit),
          null => -5,
          _ => 0,
        };

  /// 下外距：你的話下面多留一段，一輪從哪裡開始才看得出來。
  double _bottomMargin(_Unit unit) => unit.insert != null
      ? 0
      : switch (unit.type) {
          ItemType.user => 6,
          ItemType.steps || ItemType.thought || ItemType.fabricated => -5,
          // 收起的過程（`.chat-work`）下面靠近 5；下面接著縮圖列（`.chat-fold-images`，另一項、沒有外距）時，單位的底是縮圖列，
          // 跟下一項照清單的間距隔開。
          null => _foldImages(unit) ? 0 : -5,
          // 收尾列的按鈕在手機上 42 高，圖示的淡灰底仍是 36。
          ItemType.turn when _wideTargets => -3,
          _ => 0,
        };

  /// 收起的過程底下接著一排縮圖（裡面工具讀到或寫入的圖）。
  bool _foldImages(_Unit unit) {
    final fold = unit.fold;
    return fold != null && !unit.open && foldImages(_items.sublist(fold.start, fold.end)).isNotEmpty;
  }

  /// 一個 CSS 像素在這裡多長：觸控照原數，滑鼠操作時乘 desktopPx（放大 14/13 之後剛好）。
  double get _cssPx => UiScale.touchOf(context) ? 1.0 : desktopPx;

  /// 收尾列往上靠多少（`.chat-turn` 的上外距：手機 -10、滑鼠 -4）：小字自己的行高已經帶著留白，手機上每一段還佔滿 42 高。
  double _turnTop(_Unit unit) => _wideTargets ? -10 : -4;

  /// 收尾列用手機的大按鈕（觸控或窄視窗）。
  bool get _wideTargets => UiScale.mobileOf(context) || UiScale.touchOf(context);

  final _anchor = ScrollAnchorController();
  var _leadCount = 0;

  int? _sliverIndexOf(String key) {
    final at = _indexOf[key];
    return at == null ? null : _leadCount + _units.length - 1 - at;
  }

  void _onAnchorCorrected() {
    if (!mounted) return;
    _scroll.notifyAfterCorrection();
  }

  void _setStepOpen(String key, bool open, {required bool inOngoingRound}) {
    if (!open) {
      _steps[key] = false;
      _showAllSteps.remove(key);
      if (inOngoingRound) {
        _suppressedStepsRound = _ongoingSteps.roundKey;
        _suppressedStepsAnchor = key;
      }
      return;
    }
    _steps[key] = true;
    if (inOngoingRound && _autoStepsSuppressed) {
      final activeIdx = _ongoingSteps.activeStepsIndex;
      if (activeIdx >= 0 && activeIdx < _items.length) {
        final activeKey = _items[activeIdx].key;
        if (activeKey != key) _steps[activeKey] ??= false;
      }
      _suppressedStepsRound = null;
      _suppressedStepsAnchor = null;
    }
  }

  /// 展開、收起一項：點的那一列留在原處，內容往下長（網頁端是從上往下排的清單，本來就這樣）。
  /// 在同一格排版中透過 [ScrollAnchorController] 以 `scrollOffsetCorrection` 直接把標題固定於原位（或頂端安全距 `minTop`），
  /// 避免先畫錯一格再於 post-frame 捲回造成閃動。
  void _toggle(BuildContext anchor, VoidCallback change, {String? unitKey}) {
    double? top() => anchor.mounted ? _inList(anchor.findRenderObject())?.top : null;
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final view = _viewport();
    final minTop = view == null ? null : view.top + (widget.search && !_findOpen ? 46 : 12) * px;

    final before = top();
    if (before != null && _scroll.hasClients) {
      final desired = minTop == null ? before : math.max(before, minTop);
      if (unitKey != null) {
        _anchor.pinTag(unitKey, desiredTop: desired, index: () => _sliverIndexOf(unitKey));
      } else {
        // 非清單單位（如待插入氣泡）：先在 setState 前取得 RenderBox 參考，避免排版期存取停用 Element。
        final ro = anchor.mounted ? anchor.findRenderObject() : null;
        if (ro is RenderBox) {
          _anchor.pin(target: () => ro.attached ? ro : null, desiredTop: desired);
        }
      }
    }
    setState(change);
  }

  static Future<Uint8List> _loadRemoteMarkdownImage(String src) async {
    final data = Uri.parse(src).data;
    if (data != null) return data.contentAsBytes();
    final response = await http.get(Uri.parse(src));
    if (response.statusCode != 200) throw http.ClientException('HTTP ${response.statusCode}', Uri.parse(src));
    return response.bodyBytes;
  }

  static void _collectMarkdownImages(List<md.Node> nodes, void Function(String src, String alt) visit) {
    for (final node in nodes) {
      if (node is md.Element) {
        if (node.tag == 'img') {
          final src = node.attributes['src'] ?? '';
          if (src.isNotEmpty) visit(src, node.attributes['alt'] ?? '');
        } else if (node.children case final children?) {
          _collectMarkdownImages(children, visit);
        }
      }
    }
  }

  static String _baseFileName(String raw) {
    if (raw.isEmpty || raw.startsWith('data:')) return '';
    var decoded = raw;
    try {
      decoded = Uri.decodeFull(raw);
    } on ArgumentError {
      decoded = raw;
    }
    final clean = decoded.split('?').first.split('#').first;
    return clean.split(RegExp(r'[\\/]')).last;
  }

  ImageViewerEntry _entryForRef(ChatImageRef ref) {
    final base = _baseFileName(ref.file ?? ref.src ?? '');
    return ImageViewerEntry(
      load: () => widget.feed.image(ref, thumb: false),
      label: base.isNotEmpty ? base : '图片',
      fileName: base.isNotEmpty ? base : 'image.png',
    );
  }

  ImageViewerEntry? _entryForMarkdown({
    required String? uuid,
    required String src,
    required String alt,
    Future<Uint8List> Function()? overrideLoad,
  }) {
    final Future<Uint8List> Function() loader;
    if (overrideLoad != null) {
      loader = overrideLoad;
    } else if (remoteImage.hasMatch(src)) {
      loader = () => _loadRemoteMarkdownImage(src);
    } else if (uuid != null) {
      final ref = ChatImageRef(uuid: uuid, src: src);
      loader = () => widget.feed.image(ref, thumb: false);
    } else {
      return null;
    }
    final base = _baseFileName(src);
    final label = alt.isNotEmpty ? alt : (base.isNotEmpty ? base : '图片');
    final fileName = base.isNotEmpty ? base : (alt.isNotEmpty ? alt : 'image.png');
    return ImageViewerEntry(load: loader, label: label, fileName: fileName);
  }

  /// 依閱讀順序掃描目前對話可見時間軸中的所有圖片（使用者附圖、步驟／摺疊過程圖片與助理回覆／計畫中的 Markdown 圖片），
  /// 讓點擊對話中任一張圖片皆可在統一畫廊中左右滑動瀏覽整場對話的圖片。
  List<({String key, ImageViewerEntry entry})> _collectConversationGallery() {
    final items = _shownOf(widget.feed.timeline);
    final useMath = markdownPlugins.value.math != null;
    final out = <({String key, ImageViewerEntry entry})>[];
    final seen = <String>{};
    void add(String key, ImageViewerEntry entry) {
      if (seen.add(key)) out.add((key: key, entry: entry));
    }

    for (final item in items) {
      switch (item) {
        case UserItem():
          final custom = widget.userItem?.call(item);
          if (custom?.replace != null) continue;
          for (final ref in userImages(item)) {
            add('ref:${ref.key}', _entryForRef(ref));
          }
        case StepsItem():
          for (final ref in stepImages(item.steps)) {
            add('ref:${ref.key}', _entryForRef(ref));
          }
        case AssistantItem():
          _collectMarkdownImages(parseMarkdown(item.text, math: useMath), (src, alt) {
            final entry = _entryForMarkdown(uuid: item.uuid, src: src, alt: alt);
            if (entry != null) add('md:${item.key}:$src:$alt', entry);
          });
        case PlanItem():
          _collectMarkdownImages(parseMarkdown(item.text, math: useMath), (src, alt) {
            final entry = _entryForMarkdown(uuid: null, src: src, alt: alt);
            if (entry != null) add('md:${item.key}:$src:$alt', entry);
          });
        default:
          break;
      }
    }
    return out;
  }

  void _openConversationGallery({
    required String targetKey,
    required ImageViewerEntry fallbackEntry,
    List<ImageViewerEntry>? fallbackStrip,
    int fallbackIndex = 0,
  }) {
    final collected = _collectConversationGallery();
    final foundIndex = collected.indexWhere((item) => item.key == targetKey);
    final List<ImageViewerEntry> entries;
    final int initialIndex;
    if (foundIndex >= 0) {
      entries = [for (final (i, item) in collected.indexed) i == foundIndex ? fallbackEntry : item.entry];
      initialIndex = foundIndex;
    } else if (fallbackStrip != null && fallbackStrip.isNotEmpty) {
      entries = fallbackStrip;
      initialIndex = fallbackIndex.clamp(0, fallbackStrip.length - 1);
    } else {
      entries = [fallbackEntry];
      initialIndex = 0;
    }
    final copier = widget.share?.copy ?? copyPng;
    unawaited(
      showImageViewer(
        context,
        gallery: entries,
        initialIndex: initialIndex,
        saveLabel: saveImageActionLabel,
        savedLabel: savedImageActionLabel,
        onCopyEntry: (bytes, entry) async {
          await copier(Future.value(bytes), entry.suggestedFileName);
        },
        onSaveEntry: (bytes, entry) => saveImageToAlbumOrDisk(bytes, fileName: entry.suggestedFileName),
        onShareEntry: canShareImage
            ? (bytes, entry) => shareImageBytes(bytes, fileName: entry.suggestedFileName)
            : null,
      ),
    );
  }

  /// 一排縮圖（沒有圖時是 null）。點了看原圖（這時才下載原圖）；自動串聯整場對話圖片畫廊，支援左右滑動、複製、保存相簿與分享。
  Widget? _images(List<ChatImageRef> images, {bool end = false}) => images.isEmpty
      ? null
      : ChatImages(
          scope: identityHashCode(widget.feed),
          images: images,
          load: widget.feed.image,
          onOpen: (ref) {
            final index = images.indexOf(ref);
            final strip = [for (final item in images) _entryForRef(item)];
            _openConversationGallery(
              targetKey: 'ref:${ref.key}',
              fallbackEntry: _entryForRef(ref),
              fallbackStrip: strip,
              fallbackIndex: index < 0 ? 0 : index,
            );
          },
          end: end,
        );

  /// 收尾列的「复制为图片」：這一輪（從提問到收尾）照設定畫成圖片（網頁端 Conversation.tsx 的 turnShare）。
  TurnShare? _turnShare() {
    final share = widget.share;
    if (share == null) return null;
    return TurnShare(
      render: _shareRender,
      name: () => exportName(share.meta(), 'png'),
      prefs: share.prefs,
      copy: share.copy,
      onShare: share.onShare,
    );
  }

  /// 把收尾列 [key] 那一輪畫成圖片。有提問、或是頁首那一輪（前面還沒讀進來，提問可能在前面）：先往前讀到提問。其他沒有
  /// 提問的一輪（例如後台任務做完的通知讓 CLI 接著做）不必讀（讀不到會白等），從上一個收尾列之後畫起。圖片跟對話裡的
  /// 縮圖同一份快取。
  Future<RenderedImage> _shareRender(String key, ImageParts parts) async {
    final feed = widget.feed;
    // 照畫出來的項目找（CLI 停下了、紀錄還沒寫一輪結束時，最後一輪的收尾列是補上的）。
    final before = _shownOf(feed.timeline);
    final at = before.indexWhere((item) => item.key == key);
    final head = at >= 0 ? before[at] : null;
    final earlier = before.take(math.max(0, at)).any((item) => item is TurnItem);
    if ((head is TurnItem && head.prompt != null) || !earlier) await _findPrompt(key);
    if (!mounted) throw const ShareImageError('找不到这一轮的内容');
    final list = _shownOf(feed.timeline);
    final end = list.indexWhere((item) => item.key == key);
    final start = roundStart(list, end);
    final share = widget.share;
    if (end < 0 || start >= end || share == null || !mounted) throw const ShareImageError('找不到这一轮的内容');
    final scope = identityHashCode(feed);
    return renderShareImage(
      meta: share.meta(),
      turns: exportTurns(list.sublist(start, end + 1)),
      parts: parts,
      theme: TapTheme.of(context),
      load: (ref) => cachedThumb(scope, ref, feed.image),
    );
  }

  /// 往前讀到收尾列 [key] 那一輪的提問（網頁端的 findPrompt）：讀到了、前面沒有了、或多讀了五段還沒有就停；最多等 20 秒。
  Future<void> _findPrompt(String key) async {
    final feed = widget.feed;
    bool found() {
      final footer = _shownOf(feed.timeline).where((item) => item.key == key).firstOrNull;
      return footer is TurnItem && footer.prompt != null;
    }

    final until = clock.now().add(const Duration(seconds: 20));
    for (var tries = 0; tries < 5 && !found() && feed.more && mounted; tries++) {
      final left = until.difference(clock.now());
      if (left <= Duration.zero) return;
      // 別處正在往前讀（捲到頂端）：等它讀完再看。
      if (feed.older) {
        await _settled(feed).timeout(left, onTimeout: () {});
      } else {
        await feed.loadOlder().timeout(left, onTimeout: () {});
      }
    }
  }

  /// 等這一次往前讀完。
  Future<void> _settled(TranscriptSource feed) {
    final done = Completer<void>();
    void check() {
      if (feed.older || done.isCompleted) return;
      feed.removeListener(check);
      done.complete();
    }

    feed.addListener(check);
    check();
    return done.future;
  }

  /// 回覆裡的 Markdown 圖片：本機路徑經這則回覆（[uuid]）向後端要；計劃沒有 uuid，只畫網址的圖。
  MarkdownImageBuilder _markdownImage(String? uuid, {String? itemKey}) =>
      (src, alt, missing) => MarkdownImage(
        scope: identityHashCode(widget.feed),
        uuid: uuid,
        src: src,
        alt: alt,
        missing: missing,
        load: widget.feed.image,
        onOpen: (full, label) {
          final base = _baseFileName(src);
          final resolvedLabel = label ?? (base.isNotEmpty ? base : '图片');
          final fileName = base.isNotEmpty ? base : (label ?? 'image.png');
          final entry = ImageViewerEntry(load: full, label: resolvedLabel, fileName: fileName);
          _openConversationGallery(targetKey: 'md:${itemKey ?? ''}:$src:$alt', fallbackEntry: entry);
        },
      );

  /// 你的一則訊息：[Conversation.userItem] 給了畫法時照它（換掉泡泡裡的字、泡泡上面加一段，或整個換掉）。
  /// [bare]：只要泡泡（停在頁頂的那一句，上下的卡片留在清單裡）。
  Widget _withUserView(UserItem item, Widget Function(UserItem item) bubble, {bool bare = false}) {
    final view = widget.userItem?.call(item);
    if (view == null) return bubble(item);
    if (view.replace case final replace?) return replace;
    final shown = view.text == null
        ? item
        : UserItem(
            key: item.key,
            uuid: item.uuid,
            at: item.at,
            text: view.text!,
            images: item.images,
            queued: item.queued,
          );
    final above = view.above;
    final below = view.below;
    if (bare || (above == null && below == null)) return bubble(shown);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      spacing: 4 * _cssPx,
      children: [?above, bubble(shown), ?below],
    );
  }

  /// 對話的一項；這一輪還在進行時，最後一項下面接著一行「正在做什麼」。那一項就是步驟時由它自己的那一行寫，不另接。
  Widget _unit(BuildContext context, _Unit unit, List<Item> items, int lastSteps, int lastAssistant, bool live) {
    final body = _unitBody(context, unit, items, lastSteps, lastAssistant, live);
    final end = unit.key == _units.last.key;
    final tail = live && end && !(unit.insert == null && unit.fold == null && items[unit.start] is StepsItem);
    // 每一項都包著：內容往下長、這一項不再是最後一項時，元件樹的形狀不變，畫好的回覆不必重建。
    return MouseRegion(
      opaque: false,
      onEnter: (_) => _hoverTurn.value = _footerOf(unit),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          body,
          if (tail)
            Padding(
              padding: EdgeInsets.only(top: 8 * _cssPx),
              child: Builder(
                builder: (context) {
                  final doing = _doing(widget.feed.timeline);
                  return DoingLine(
                    label: doing.label,
                    children: [_DoingText(doing), if (doing.since case final since?) _doingElapsed(context, since)],
                  );
                },
              ),
            ),
          if (widget.next case final next? when end) NextWaitingLine(title: next.title, onTap: next.open),
        ],
      ),
    );
  }

  /// 滑鼠停在哪一輪（那一輪收尾列的 key）：收尾列右邊的按鈕照它顯示。離開對話區才清掉，兩項之間的空隙不算離開。
  final _hoverTurn = ValueNotifier<String?>(null);

  /// 這個單位屬於哪一輪：往下找到的第一個收尾列；中間隔著你的下一句話就沒有（還在進行、或停掉的一輪）。
  String? _footerOf(_Unit unit) {
    if (unit.insert != null) return null;
    for (var at = unit.start; at < _items.length; at++) {
      final item = _items[at];
      if (item is TurnItem) return item.key;
      if (at > unit.start && item is UserItem && !insertedAt(_items, at)) return null;
    }
    return null;
  }

  /// 先停下來等什麼：重新連線、壓縮上下文、等子代理回來；都不是時是 null。
  String? get _waitingText =>
      widget.reconnecting ??
      (widget.compacting
          ? '正在压缩上下文'
          : switch (widget.waiting) {
              final waiting? => '${waitingFor(waiting.agents, waiting.workflows)}回来',
              null => null,
            });

  /// 這一刻在做什麼：正在執行的工具優先，其次是想好的下一步（思考的標題），都沒有時只寫「工作中」，不猜。
  _Doing _doing(Timeline timeline) {
    final since = timeline.lastPromptAt;
    _Doing say(String verb, [String object = '']) => (
      verb: verb,
      object: object,
      code: false,
      shell: false,
      since: since,
      label: object.isEmpty ? verb : '$verb $object',
    );
    if (_waitingText case final waiting?) return say(waiting);
    final step = timeline.open;
    if (step == null) {
      final thought = shownThought(timeline.items, null)?.trim() ?? '';
      return thought.isEmpty ? say('工作中') : say('思考', thought);
    }
    final verb = _toolVerb(step);
    final description = step.description ?? '';
    if (description.isNotEmpty) return say(verb, description);
    final summary = toolSummary(step).split('\n').first;
    return (
      verb: verb,
      object: summary,
      code: true,
      shell: step.name == 'Bash',
      since: since,
      label: '$verb $summary'.trim(),
    );
  }

  /// 排在展開的過程那一份記錄裡的：步驟與思考。
  static bool _inRecord(Item item) => item is StepsItem || item is ThoughtItem;

  /// 相鄰的幾段步驟與思考合成一段：思考跟其他動作一樣是記錄裡的一列。
  static StepsItem _record(List<Item> items) => StepsItem(
    key: items.last.key,
    at: items.first.at,
    steps: [
      for (final item in items)
        switch (item) {
          StepsItem(:final steps) => steps,
          ThoughtItem(:final key, :final at, :final text, :final ms, :final title, :final summary) => [
            ThinkingStep(key: key, at: at, text: text ?? '', ms: ms, title: title, summary: summary),
          ],
          _ => const <Step>[],
        },
    ].expand((steps) => steps).toList(),
  );

  Widget _unitBody(BuildContext context, _Unit unit, List<Item> items, int lastSteps, int lastAssistant, bool live) {
    if (unit.insert case final insert?) return Builder(builder: insert.builder);
    final fold = unit.fold;
    if (fold != null) {
      final inside = items.sublist(fold.start, fold.end);
      return _FoldRow(
        fold: fold,
        items: inside,
        answer: fold.end < items.length ? items[fold.end] : null,
        // 收起來時，裡面工具讀到的圖照樣顯示（圖片不摺疊）；展開後由各步驟自己顯示。
        images: unit.open ? null : _images(foldImages(inside)),
        weave: widget.weave,
        past: items.skip(fold.end).any((item) => item is UserItem),
        open: unit.open,
        onToggle: () => _toggle(context, () {
          if (!_openFolds.remove(fold.key)) _openFolds.add(fold.key);
        }, unitKey: unit.key),
      );
    }
    // 展開的過程裡（[_unitsOf]）：這一塊是相鄰的幾段步驟與思考合起來的一份記錄，上面已經有整輪的那一行。
    final record = unit.open && unit.type == ItemType.steps;
    final item = record ? _record(items.sublist(unit.start, unit.end)) : items[unit.start];
    final last = unit.start == items.length - 1;
    void toggleClamp(String key) => _toggle(context, () {
      if (!_clamps.remove(key)) _clamps.add(key);
    }, unitKey: unit.key);
    return switch (item) {
      UserItem() => _withUserView(
        item,
        (shown) => _UserBubble(
          item: shown,
          inserted: insertedAt(items, unit.start),
          late: widget.lateInserts.contains(item.key),
          flash: _flash?.key == item.key ? _flash!.at : null,
          images: _images(userImages(item), end: true),
          open: _clamps.contains(item.key) || _hit(context, shown.text),
          onToggle: () => _toggle(context, () {
            if (!_clamps.remove(item.key)) _clamps.add(item.key);
          }, unitKey: unit.key),
          onEditPrompt: widget.onEditPrompt,
        ),
      ),
      CommandItem() => _CommandPill(item),
      OutputItem() => _OutputBlock(
        item: item,
        open: _clamps.contains(item.key) || _hit(context, item.text),
        onToggle: () => _toggle(context, () {
          if (!_clamps.remove(item.key)) _clamps.add(item.key);
        }, unitKey: unit.key),
      ),
      AssistantItem() => FindBlockScope(
        block: item.key,
        child:
            live &&
                unit.start == items.length - 1 &&
                unit.start == lastAssistant &&
                lastAssistant > _lastTurn &&
                item.text.trim().isNotEmpty
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  _Reply(
                    tables: _tables,
                    block: item.key,
                    streaming: true,
                    text: item.text,
                    image: _markdownImage(item.uuid, itemKey: item.key),
                    reply: widget.reply,
                    uuid: item.uuid,
                    cwd: item.cwd,
                    onFileAt: widget.onOpenFileAt,
                  ),
                  _StreamingCopyBar(text: item.text),
                ],
              )
            : _Reply(
                tables: _tables,
                block: item.key,
                streaming: live && last,
                text: item.text,
                image: _markdownImage(item.uuid, itemKey: item.key),
                reply: widget.reply,
                uuid: item.uuid,
                cwd: item.cwd,
                onFileAt: widget.onOpenFileAt,
              ),
      ),
      ThoughtItem() => _Thought(
        item,
        open: _clamps.contains(item.key),
        onToggle: () => toggleClamp(item.key),
        onFileAt: widget.onOpenFileAt,
      ),
      StepsItem() => () {
        final inOngoingRound = live && unit.start >= _ongoingSteps.roundStart;
        final isLatestRoundSteps = inOngoingRound && unit.start == _ongoingSteps.activeStepsIndex;
        final manualOpen = _steps[item.key];
        final searchOpen = ChatFindScope.of(context) != null && _itemHit(item);
        final autoOpen = item.key == _autoOpenStepsKey;
        final stepOpen = record || (manualOpen ?? autoOpen) || searchOpen;
        final mark = _stepMark != null && item.steps.any((step) => step.key == _stepMark!.step)
            ? (step: _stepMark!.step, at: _stepMark!.at, anchor: _stepKey)
            : null;
        final capRows =
            stepOpen &&
            !record &&
            manualOpen == null &&
            !searchOpen &&
            mark == null &&
            !_showAllSteps.contains(item.key);
        return _Steps(
          item: item,
          heads: _openStepHeads,
          canCollapse: _query.isEmpty,
          mark: mark,
          images: _images(stepImages(item.steps)),
          // 搜尋中，步驟裡有符合處就展開；自動展開時限制列數，點過「前面 N 步」或手動點開時列出全部。
          open: stepOpen,
          maxRows: capRows ? (UiScale.mobileOf(context) ? mobileAutoStepRows : desktopAutoStepRows) : null,
          onShowAll: () => _toggle(context, () => _showAllSteps.add(item.key), unitKey: unit.key),
          bare: record,
          live: isLatestRoundSteps,
          doing: live && last ? _doing(widget.feed.timeline) : null,
          weave: widget.weave,
          // 開子代理的那一步照工具呼叫的 ID 對上子代理的清單；對不上時照這一項屬於哪一輪算狀態。
          agents: _agents,
          round: unit.start <= _lastTurn
              ? RoundState.done
              : live
              ? RoundState.ongoing
              : RoundState.stopped,
          onAgent: widget.onSubagent ?? (_) => widget.onMissing('子代理的过程'),
          tools: _tools,
          groups: _groups,
          onToggle: (open) =>
              _toggle(context, () => _setStepOpen(item.key, open, inOngoingRound: inOngoingRound), unitKey: unit.key),
          onTool: (key) => _toggle(context, () {
            if (!_tools.remove(key)) _tools.add(key);
          }, unitKey: unit.key),
          onGroup: (key, open) => _toggle(context, () {
            _groups[key] = open;
            if (open) _showAllSteps.add(item.key);
          }, unitKey: unit.key),
          onFileAt: widget.onOpenFileAt,
        );
      }(),
      PlanItem() => FindBlockScope(
        block: item.key,
        child: _Plan(
          item: item,
          tables: _tables,
          image: _markdownImage(null, itemKey: item.key),
          reply: widget.reply,
          onFileAt: widget.onOpenFileAt,
        ),
      ),
      TurnItem() => _TurnFooter(
        item: item,
        recapOpen: _clamps.contains('${item.key}:recap'),
        onRecapToggle: () => toggleClamp('${item.key}:recap'),
        outcome: _outcome(items, unit.start),
        hovered: _hoverTurn,
        share: _turnShare(),
        onMissing: widget.onMissing,
        onResult: widget.onResult,
        onChanges: widget.onTurnChanges,
        onPrompt: _jumpTo,
        onFileAt: widget.onOpenFileAt,
        // 頁首那一輪的提問還沒讀進來（第一頁只讀紀錄最後一段，這一輪又很長；網頁端的 cut）：只會是清單裡第一個收尾列。
        cut: item.key == _firstTurn && item.prompt == null && widget.feed.more,
        findPrompt: _promptOf,
        // 分叉只放在最新一則回覆的收尾列（CLI 只能從目前為止整段分叉）。
        onFork: item.key == _latestTurn ? widget.onFork : null,
        onRewind: switch (widget.onRewind) {
          final rewind? => (prompt) => rewind(prompt, item.key),
          null => null,
        },
        rewindHint: cliOf(widget.agent)?.rewind?.command,
        rewindMenu: switch (widget.rewindMenu) {
          final menu? => (button) => menu(item.key, button),
          null => null,
        },
      ),
      CompactItem() => const _Divider('上下文已压缩'),
      PauseItem() => _Divider('这一轮先停下，${waitingFor(item.agents, item.workflows)}回来'),
      RecapItem() => _Recap(
        item.text,
        block: item.key,
        open: _clamps.contains(item.key),
        onToggle: () => toggleClamp(item.key),
        onFileAt: widget.onOpenFileAt,
      ),
      ErrorItem() => _Notice(icon: TapIcon.triangleAlert, error: true, block: item.key, text: errorText(item)),
      NoticeItem() => _Notice(icon: TapIcon.info, block: item.key, text: item.text),
      FabricatedItem() => _Fabricated(item, open: _clamps.contains(item.key), onToggle: () => toggleClamp(item.key)),
      FallbackItem() => _Notice(icon: TapIcon.arrowLeftRight, block: item.key, text: fallbackText(item.from, item.to)),
    };
  }
}

/// 搜尋中這一段字有沒有符合處（收起來的內容有的話自動展開）。
bool _hit(BuildContext context, String text) => ChatFindScope.of(context)?.hits(text) ?? false;

/// 搜尋中有符合處的一段字畫成標示的樣子（FindText，整段展開、不截斷），不然照 [plain] 畫。
Widget _findable(
  BuildContext context,
  String block,
  String text,
  TextStyle style,
  Widget plain, {
  List<InlineSpan>? spans,
  TextSpan? lead,
}) => _hit(context, text) ? FindText(text, block: block, style: style, spans: spans, lead: lead) : plain;

/// 聽 SelectableRegion 的選取狀態：開始選（拖動滑鼠、拖動選取把手）時 [onChange] 收到 true，選好了收到 false。
class _SelectionWatch extends StatefulWidget {
  const _SelectionWatch({required this.onChange, required this.child});

  final ValueChanged<bool> onChange;
  final Widget child;

  @override
  State<_SelectionWatch> createState() => _SelectionWatchState();
}

class _SelectionWatchState extends State<_SelectionWatch> {
  ValueListenable<SelectableRegionSelectionStatus>? _status;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final status = SelectableRegionSelectionStatusScope.maybeOf(context);
    if (status == _status) return;
    _status?.removeListener(_changed);
    _status = status?..addListener(_changed);
  }

  @override
  void dispose() {
    _status?.removeListener(_changed);
    super.dispose();
  }

  void _changed() => widget.onChange(_status?.value == SelectableRegionSelectionStatus.changing);

  @override
  Widget build(BuildContext context) => widget.child;
}

class _CollapseBar extends StatelessWidget {
  const _CollapseBar({required this.target, required this.onTap, required this.onAll, required this.px});

  final _CollapseTarget target;
  final VoidCallback onTap;
  final VoidCallback? onAll;
  final double px;

  @override
  Widget build(BuildContext context) {
    final colors = TapTheme.colorsOf(context);
    Widget button(String label, TapIcon icon, VoidCallback action, [String? detail]) => FocusTap(
      onTap: action,
      radius: TapSizes.radiusPill,
      unit: px,
      child: Semantics(
        button: true,
        container: true,
        label: detail == null ? label : '$label，$detail',
        onTap: action,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: NoSelectTap(
            onTap: action,
            child: Container(
              height: 30 * 13 / 14,
              decoration: BoxDecoration(
                color: colors.panelBg,
                border: Border.all(color: colors.border, width: px),
                borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                boxShadow: TapTheme.of(context).shadows.shadowFloat,
              ),
              padding: EdgeInsets.only(left: 10 * px, right: 12 * px),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 5 * px,
                children: [
                  TapIconView(icon, size: 14 * px, stroke: 2, color: colors.fg2),
                  Flexible(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(12.5 * 13 / 14, color: colors.fg2),
                    ),
                  ),
                  if (detail != null)
                    Flexible(
                      child: Text(
                        detail,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(11.5 * 13 / 14, color: colors.mutedFg),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      mainAxisSize: MainAxisSize.min,
      spacing: 6 * px,
      children: [
        Flexible(flex: 2, child: button(target.fold ? '收起过程' : '收起步骤', TapIcon.chevronUp, onTap, target.label)),
        if (onAll != null) Flexible(child: button('全部收起', TapIcon.chevronsDownUp, onAll!)),
      ],
    );
  }
}

/// 等你的審批／提問卡捲出對話可視區域時，在底部拇指熱區懸浮的回到卡片膠囊。
class _WaitingReturnBar extends StatelessWidget {
  const _WaitingReturnBar({required this.onTap, required this.px, this.label, this.count = 0});

  final VoidCallback onTap;
  final double px;
  final String? label;
  final int count;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final touch = UiScale.touchOf(context);
    final summary = (label?.trim().isNotEmpty ?? false) ? label!.trim() : '有待处理审批';
    final extra = count > 1 ? ' · 还有 ${count - 1} 项' : '';
    final fullText = '$summary$extra';
    final height = touch ? 36.0 : 30 * 13 / 14;
    return TouchHitPad(
      minHeight: touch ? 40 : 0,
      child: FocusTap(
        onTap: onTap,
        radius: TapSizes.radiusPill,
        unit: px,
        child: Semantics(
          button: true,
          container: true,
          label: '$fullText，去处理',
          onTap: onTap,
          excludeSemantics: true,
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: NoSelectTap(
              behavior: HitTestBehavior.opaque,
              onTap: onTap,
              child: Container(
                height: height,
                padding: EdgeInsets.symmetric(horizontal: 12 * px),
                decoration: BoxDecoration(
                  color: c.panelBg,
                  border: Border.all(color: mix(c.warning, 0.45, c.border), width: px),
                  borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                  boxShadow: scaledShadows(theme.shadows.shadowFloat, px),
                ).withInset(scaledShadows(theme.shadows.floatInset, px)),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 6 * px,
                  children: [
                    TapIconView(TapIcon.circleAlert, size: 14 * px, color: c.warning),
                    Flexible(
                      child: Text(
                        fullText,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(12 * 13 / 14, weight: FontWeight.w500, color: c.fg),
                      ),
                    ),
                    Text(
                      '去处理',
                      maxLines: 1,
                      softWrap: false,
                      style: TapText.sans(11.6 * 13 / 14, weight: FontWeight.w600, color: c.brand),
                    ),
                    TapIconView(TapIcon.arrowDown, size: 13 * px, stroke: 2, color: c.brand),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 畫面上的一個單位：畫出來時登記、拿掉時取消（對話搜尋找看得到的範圍、捲到還沒畫出來的那一處時用）。
class _Shown extends StatefulWidget {
  const _Shown({required this.id, required this.shown, required this.child});

  final String id;
  final Map<String, BuildContext> shown;
  final Widget child;

  @override
  State<_Shown> createState() => _ShownState();
}

class _ShownState extends State<_Shown> {
  @override
  void initState() {
    super.initState();
    widget.shown[widget.id] = context;
  }

  @override
  void didUpdateWidget(_Shown old) {
    super.didUpdateWidget(old);
    if (old.id != widget.id) {
      if (identical(old.shown[old.id], context)) old.shown.remove(old.id);
      widget.shown[widget.id] = context;
    }
  }

  @override
  void dispose() {
    if (identical(widget.shown[widget.id], context)) widget.shown.remove(widget.id);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// 上面還有更早的內容（`.chat-older`）：觸控高度 ≥36px，下面隔 8（第一項的負上外距 [pull] 挪進這 8 裡）；
/// 讀取中顯示小轉圈，失敗時顯式提示「加载失败，点击重试」。
class _Older extends StatelessWidget {
  const _Older({required this.loading, required this.onTap, this.pull = 0, this.failed = false});

  final bool loading;
  final VoidCallback onTap;

  /// 下面那一項往上挪多少（負的，已經換算過）。
  final double pull;

  /// 上一次讀取更早的內容未有進展或失敗時為 true，顯示可點擊的重試輕提示。
  final bool failed;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    return Padding(
      padding: EdgeInsets.only(bottom: math.max(0.0, 8 * px + pull)),
      child: SizedBox(
        height: failed ? null : 32 * px,
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: 32 * px),
          child: Center(
            child: loading
                ? Semantics(
                    label: '正在读取更早的内容',
                    child: Spinner(size: 15 * px, color: c.mutedFg),
                  )
                : TouchHitPad(
                    minWidth: touch ? 110 : 0,
                    minHeight: touch ? 38 : 0,
                    child: FocusTap(
                      onTap: onTap,
                      radius: TapSizes.radiusPill,
                      unit: px,
                      child: Semantics(
                        button: true,
                        container: true,
                        label: failed ? '加载失败，点击重试' : '读取更早的内容',
                        onTap: onTap,
                        excludeSemantics: true,
                        child: MouseRegion(
                          cursor: SystemMouseCursors.click,
                          child: NoSelectTap(
                            behavior: HitTestBehavior.opaque,
                            onTap: onTap,
                            child: failed
                                ? Container(
                                    constraints: BoxConstraints(minHeight: touch ? 36 : 26 * px),
                                    padding: EdgeInsets.symmetric(horizontal: 12 * px, vertical: (touch ? 6 : 3) * px),
                                    decoration: BoxDecoration(
                                      color: mix(c.destructive, 0.08, c.surface, space: MixSpace.oklab),
                                      border: Border.all(
                                        color: mix(c.destructive, 0.35, c.border, space: MixSpace.oklab),
                                        width: px,
                                      ),
                                      borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                                    ),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      spacing: 5 * px,
                                      children: [
                                        TapIconView(TapIcon.rotateCw, size: 12.5 * px, color: c.destructive),
                                        Text(
                                          '加载失败，点击重试',
                                          style: TapText.sans(
                                            11.1429,
                                            height: 16.7143,
                                            weight: FontWeight.w500,
                                            color: c.destructive,
                                          ),
                                        ),
                                      ],
                                    ),
                                  )
                                // 主題的掛勾樣式（`[data-part="float-button"]`，`.chat-older > button`）：底、框、圓角與字。
                                : ThemePart(
                                    part: 'float-button',
                                    builder: (context, part) {
                                      final text = Text(
                                        PartText.text(part, '读取更早的内容'),
                                        style: PartText.style(
                                          part,
                                          TapText.sans(11.1429, height: 16.7143, color: c.mutedFg),
                                        ),
                                      );
                                      final padding = EdgeInsets.symmetric(horizontal: 12 * px, vertical: 3 * px);
                                      if (part.isEmpty) return Padding(padding: padding, child: text);
                                      return Container(
                                        padding: padding,
                                        decoration: PartSurface(
                                          part,
                                          color: const Color(0x00000000),
                                          radius: BorderRadius.circular(TapSizes.radiusPill),
                                          current: c.mutedFg,
                                          scale: px,
                                        ).decoration(context),
                                        child: text,
                                      );
                                    },
                                  ),
                          ),
                        ),
                      ),
                    ),
                  ),
          ),
        ),
      ),
    );
  }
}

/// 依目前可用寬度計算純文字是否實際超過 `lines + 1` 行（只多出 1 行時不折疊，避免為了隱藏 1 行反降資訊密度）；
/// 超出時回傳第 `lines` 行結尾的安全字元位置，讓收起狀態只繪製可見行。
({bool overflow, int? cutoff}) _measureClamped({
  required String text,
  required TextStyle style,
  required double maxWidth,
  required int lines,
  required TextDirection textDirection,
  required TextScaler textScaler,
  TextSpan? lead,
}) {
  if (text.isEmpty || maxWidth <= 0) return (overflow: false, cutoff: null);
  final limit = lines + 1;
  final cap = (limit + 2) * 260;
  final sample = text.length > cap ? text.characters.take(cap).toString() : text;
  final leadLen = lead?.toPlainText().length ?? 0;
  final painter = TextPainter(
    text: TextSpan(
      style: style,
      children: [
        ?lead,
        TextSpan(text: sample),
      ],
    ),
    maxLines: limit,
    textDirection: textDirection,
    textScaler: textScaler,
  )..layout(maxWidth: maxWidth);
  final overflow = text.length > cap || painter.didExceedMaxLines;
  int? cutoff;
  if (overflow) {
    final metrics = painter.computeLineMetrics();
    if (metrics.length >= lines) {
      final last = metrics[lines - 1];
      var cut = (painter.getPositionForOffset(Offset(maxWidth, last.baseline)).offset - leadLen).clamp(
        0,
        sample.length,
      );
      // 避免把 UTF-16 代理對（emoji 等）從中間切開。
      if (cut > 0 && cut < sample.length && (sample.codeUnitAt(cut) & 0xfc00) == 0xdc00) cut--;
      if (cut > 0 && cut < text.length) cutoff = cut;
    }
  }
  painter.dispose();
  return (overflow: overflow, cutoff: cutoff);
}

/// 僅完全不透明（alpha == 1）的背景色才可作為末行右側淡出遮罩；半透明或無純色背景時回傳 null，改將「展开」置於內容下方。
Color? _opaqueFade(Color? color) => color != null && color.a >= 1.0 ? color : null;

/// 收起時將「展开」以不透明背景色橫向漸層疊在末行右側，不額外佔一整行；左側漸隱留白併入按鈕點擊區，
/// 並以 TouchHitPad 將觸控命中區擴至 ≥36px 高；展開時或底色非完全不透明時置於內容下方。
Widget _withExpandToggle({
  required Widget content,
  required bool overflow,
  required bool open,
  required Widget toggle,
  Color? fade,
}) {
  if (!overflow) return content;
  final opaqueFade = _opaqueFade(fade);
  if (!open && opaqueFade != null) {
    return Stack(
      clipBehavior: Clip.none,
      children: [
        content,
        Positioned(
          right: 0,
          bottom: 0,
          child: Builder(
            builder: (context) {
              final touch = UiScale.touchOf(context);
              return TouchHitPad(
                minWidth: touch ? 64 : 0,
                minHeight: touch ? 36 : 0,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      stops: const [0, 0.36, 1],
                      colors: [opaqueFade.withValues(alpha: 0), opaqueFade, opaqueFade],
                    ),
                  ),
                  child: toggle,
                ),
              );
            },
          ),
        ),
      ],
    );
  }
  return Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    mainAxisSize: MainAxisSize.min,
    children: [content, toggle],
  );
}

class _Toggle extends StatelessWidget {
  const _Toggle({
    required this.open,
    required this.color,
    required this.onTap,
    this.height = 16.7143,
    this.bottom = 0,
    this.inline = false,
  });

  final bool open;
  final Color color;
  final VoidCallback onTap;

  /// 行高與按鈕下面多留的間距，照純文字區塊原本的排法。
  final double height;
  final double bottom;

  /// 收起狀態疊於末行右側時不加上方留白，並把左側 26px 漸隱留白併入點擊區。
  final bool inline;

  @override
  Widget build(BuildContext context) {
    final label = open ? '收起' : '展开';
    final touch = UiScale.touchOf(context);
    final button = FocusTap(
      onTap: onTap,
      radius: TapSizes.radiusXs * 6 / 5,
      child: Semantics(
        container: true,
        button: true,
        expanded: open,
        label: label,
        onTap: onTap,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: NoSelectTap(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: inline
                ? Padding(
                    padding: const EdgeInsets.only(left: 26, right: 2),
                    child: Text(
                      label,
                      style: TapText.sans(11.1429, height: height, weight: FontWeight.w500, color: color),
                    ),
                  )
                : ConstrainedBox(
                    constraints: BoxConstraints(minHeight: touch ? 34 : 0),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      widthFactor: 1,
                      child: Padding(
                        padding: EdgeInsets.only(top: touch ? 4 : 3, bottom: bottom, right: 8),
                        child: Text(
                          label,
                          style: TapText.sans(11.1429, height: height, weight: FontWeight.w500, color: color),
                        ),
                      ),
                    ),
                  ),
          ),
        ),
      ),
    );
    if (inline) return button;
    return TouchHitPad(minWidth: touch ? 56 : 0, minHeight: touch ? 36 : 0, child: button);
  }
}

/// 泡泡的行高（倍數），跟回覆一樣。
const _bubbleLine = 1.6;

/// 你的話那一塊的內距。停在頁頂的那一行照它算高度。
EdgeInsets _bubblePadding(BuildContext context) => UiScale.mobileOf(context)
    ? const EdgeInsets.symmetric(horizontal: 14, vertical: 9)
    : EdgeInsets.symmetric(horizontal: 16 * cssPx(context), vertical: 10 * cssPx(context));

/// 你的訊息（`.chat-user .bubble`）：靠右，最寬 78%（手機 84%），中性淡灰底；超過 12 行收起來。左側寫時間。中途插入的
/// （`.is-queued`）底下標「插入当前回合」，⚡ 送出、插入前這一輪就已結束的底下註明一句（較淡）；⚡ 插入或直接送出、還沒出現在
/// 紀錄裡的也照這個畫（[pending]）。已落地的文字泡泡下方附輕量操作列（复制、编辑重发）；桌面端亦支援右鍵選單與滑入顯示。
class _UserBubble extends StatefulWidget {
  const _UserBubble({
    required this.item,
    required this.images,
    required this.open,
    required this.onToggle,
    this.flash,
    this.inserted = false,
    this.late = false,
    this.lines = 12,
    this.pending,
    this.pendingIcon = TapIcon.zap,
    this.pendingBrand = true,
    this.onEditPrompt,
    this.pinned = false,
  });

  final UserItem item;

  /// 停在頁頂的那一份（question_pin.dart）：只有一行、放不下就省略，不展開、不浮出操作列。
  final bool pinned;

  /// 中途插入的訊息（SDK 在工具結果後面送進來的一般訊息也算，網頁端 ChatItem 的 inserted）：跟排隊插入的一樣標出來。
  final bool inserted;

  /// ⚡ 送出、插入前這一輪就已結束，CLI 改成新的一輪送出（網頁端的 late）：底下以淡色註明（`.bubble-meta.is-late`）。
  final bool late;

  /// 超過幾行收起來（網頁端 Clamp 的 lines：你的訊息 12，待插入的 6）。
  final int lines;

  /// 待落地氣泡（直接送出或 ⚡ 插入）底下那一行的字：氣泡較淡（0.6），不算進對話內搜尋。
  final String? pending;

  /// 待落地氣泡底下狀態列的圖示與是否以品牌色呈現。
  final TapIcon pendingIcon;
  final bool pendingBrand;

  /// 從跳轉點跳過來的時刻：泡泡外面亮一圈品牌色，1.6 秒淡掉（`.chat-user.is-jump .bubble` 的 flash-ring）。
  final int? flash;

  /// 附的圖（`.chat-images.is-end`，在泡泡上面）。
  final Widget? images;
  final bool open;
  final VoidCallback onToggle;

  /// 點擊「编辑重发」時的回呼。
  final void Function(String text)? onEditPrompt;

  @override
  State<_UserBubble> createState() => _UserBubbleState();
}

class _UserBubbleState extends State<_UserBubble> {
  final _portal = FloatPortalController(debugLabel: 'user-bubble-actions');
  var _bubbleHover = false;
  var _stripHover = false;
  var _showActions = false;
  var _copied = false;
  var _lastTouch = false;
  Timer? _copyTimer;
  ScrollPosition? _scroll;

  bool get _hover => _bubbleHover || _stripHover;
  bool get _hasMenu => widget.pending == null && widget.item.text.trim().isNotEmpty;
  bool get _canAct => _hasMenu && !widget.pinned;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!TickerMode.valuesOf(context).enabled && (_hover || _portal.isShowing)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _dismissHover();
      });
    }
  }

  @override
  void didUpdateWidget(_UserBubble old) {
    super.didUpdateWidget(old);
    if (!_canAct && _portal.isShowing) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _dismissHover();
      });
    }
  }

  @override
  void dispose() {
    _detachScroll();
    _copyTimer?.cancel();
    super.dispose();
  }

  void _attachScroll() {
    if (_scroll != null) return;
    _scroll = Scrollable.maybeOf(context)?.position;
    _scroll?.addListener(_onScroll);
  }

  void _detachScroll() {
    _scroll?.removeListener(_onScroll);
    _scroll = null;
  }

  void _onScroll() {
    final scroll = _scroll;
    if (scroll == null || !scroll.hasPixels) return;
    if (scroll.userScrollDirection != ScrollDirection.idle) _dismissHover();
  }

  void _syncPortal() {
    final want = !_lastTouch && _canAct && (_hover || _copied);
    if (want) {
      if (!_portal.isShowing) {
        _portal.show();
        _attachScroll();
      }
    } else if (_portal.isShowing) {
      _portal.hide();
      _detachScroll();
    }
  }

  void _updateHover({bool? bubble, bool? strip, bool? copied}) {
    final nextBubble = bubble ?? _bubbleHover;
    final nextStrip = strip ?? _stripHover;
    final nextCopied = copied ?? _copied;
    final changed = nextBubble != _bubbleHover || nextStrip != _stripHover || nextCopied != _copied;
    if (changed) {
      setState(() {
        _bubbleHover = nextBubble;
        _stripHover = nextStrip;
        _copied = nextCopied;
      });
    }
    _syncPortal();
  }

  void _dismissHover() {
    _detachScroll();
    if (_portal.isShowing) _portal.hide();
    if (_bubbleHover || _stripHover) {
      setState(() {
        _bubbleHover = false;
        _stripHover = false;
      });
    }
  }

  Future<void> _copyPrompt() async {
    await Clipboard.setData(ClipboardData(text: widget.item.text));
    if (!mounted) return;
    _copyTimer?.cancel();
    _updateHover(copied: true);
    _copyTimer = Timer(const Duration(milliseconds: 1500), () {
      if (mounted) _updateHover(copied: false);
    });
  }

  void _openContextMenu(Offset globalPos) {
    final text = widget.item.text;
    if (!_hasMenu) return;
    _dismissHover();
    final edit = widget.onEditPrompt;
    showContextMenu(
      context,
      x: globalPos.dx,
      y: globalPos.dy,
      items: [
        MenuEntry(id: 'copy-prompt', label: '复制提问', icon: TapIcon.copy, run: _copyPrompt),
        if (edit != null) MenuEntry(id: 'edit-prompt', label: '编辑重发', icon: TapIcon.pencil, run: () => edit(text)),
      ],
    );
  }

  Widget _buildHoverOverlay(
    BuildContext context,
    OverlayChildLayoutInfo info, {
    required double k,
    required double maxWidth,
    required Widget? actionStrip,
  }) {
    if (actionStrip == null) return const SizedBox.shrink();
    final anchor = MatrixUtils.transformRect(info.childPaintTransform, Offset.zero & info.childSize);
    if (anchor.isEmpty || !anchor.left.isFinite || !anchor.top.isFinite) return const SizedBox.shrink();
    // 頂邊向上重疊氣泡下緣 2*k（opaque: false 不阻擋氣泡命中與點擊），讓滑鼠從氣泡任一處直下或斜移至按鈕列時
    // 全程不中斷懸停，且按鈕畫在 FloatPortal 浮層內可正常命中點擊，不改變氣泡與下方訊息的排版位置。
    final overlap = 2 * k;
    final minWidth = math.min(anchor.width, anchor.right);
    final limitWidth = math.max(minWidth, math.min(maxWidth, anchor.right));
    return Positioned(
      top: anchor.bottom - overlap,
      right: math.max(0, info.overlaySize.width - anchor.right),
      child: MouseRegion(
        opaque: false,
        onEnter: (_) => _updateHover(strip: true),
        onExit: (_) => _updateHover(strip: false),
        child: ConstrainedBox(
          constraints: BoxConstraints(minWidth: minWidth, maxWidth: limitWidth),
          child: Align(
            alignment: Alignment.topRight,
            widthFactor: 1,
            heightFactor: 1,
            child: Padding(
              padding: EdgeInsets.only(top: overlap + 2 * k, right: 2 * k),
              child: actionStrip,
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    _lastTouch = touch;
    if (touch && _portal.isShowing) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _lastTouch) _dismissHover();
      });
    }
    final k = cssPx(context);
    final item = widget.item;
    final pending = widget.pending;
    final isSteer = item.queued == true || widget.inserted;
    final pictures = item.images != null && item.uuid == null;
    final canAct = _canAct;
    final timeLabel = item.at == null ? null : format.clock(item.at!, clock.now().millisecondsSinceEpoch);
    final showStrip = canAct && (touch ? (_showActions || _copied) : (_hover || _copied));

    Widget miniAction({
      required TapIcon icon,
      required String label,
      required String semantics,
      required VoidCallback onTap,
      Color? tint,
    }) {
      final fg = tint ?? c.mutedFg;
      return TouchHitPad(
        minWidth: touch ? 36 : 0,
        minHeight: touch ? 36 : 0,
        child: FocusTap(
          onTap: onTap,
          radius: TapSizes.radiusXs * 6 / 5,
          unit: k,
          child: Semantics(
            button: true,
            container: true,
            label: semantics,
            onTap: onTap,
            excludeSemantics: true,
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              child: NoSelectTap(
                behavior: HitTestBehavior.opaque,
                onTap: onTap,
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: 4 * k, vertical: 2 * k),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 3 * k,
                    children: [
                      TapIconView(icon, size: 11.5 * k, color: fg),
                      Text(label, maxLines: 1, softWrap: false, style: TapText.sans(10.2143, height: 14, color: fg)),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    final actionStrip = showStrip
        ? Wrap(
            alignment: WrapAlignment.end,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 6 * k,
            runSpacing: 2 * k,
            children: [
              if (touch || _hover || _copied) ...[
                miniAction(
                  icon: _copied ? TapIcon.check : TapIcon.copy,
                  label: _copied ? '已复制' : '复制',
                  semantics: _copied ? '已复制提问' : '复制提问',
                  tint: _copied ? c.success : c.mutedFg,
                  onTap: _copyPrompt,
                ),
                if (widget.onEditPrompt != null)
                  miniAction(
                    icon: TapIcon.pencil,
                    label: '编辑重发',
                    semantics: '编辑并重新发送',
                    onTap: () => widget.onEditPrompt!(item.text),
                  ),
              ],
            ],
          )
        : null;

    return LayoutBuilder(
      builder: (context, box) {
        final mobile = UiScale.mobileOf(context);
        final maxWidth = box.maxWidth * (mobile ? 0.84 : 0.78);
        final padding = _bubblePadding(context);
        // 時間寫在泡泡左側、跟第一行對齊，一直看得到：往回找哪一段話是什麼時候說的，不必逐則滑過。
        final lineHeight = ChatText.sizeOf(context) * _bubbleLine;
        Widget timed(Widget child, {required double top, double? limit}) => Row(
          mainAxisAlignment: MainAxisAlignment.end,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (timeLabel != null) ...[
              Padding(
                padding: EdgeInsets.only(top: top),
                child: Text(
                  timeLabel,
                  maxLines: 1,
                  softWrap: false,
                  style: TapText.sans(
                    12 * k,
                    height: lineHeight,
                    color: c.mutedFg,
                  ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                ),
              ),
              SizedBox(width: (mobile ? 10 : 12) * k),
            ],
            Flexible(
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: limit ?? maxWidth),
                child: child,
              ),
            ),
          ],
        );
        final hasText = widget.pinned || item.text.isNotEmpty || (item.images == null && widget.images == null);
        final column = Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            if (widget.images case final images?)
              // 縮圖不受泡泡的最寬限制：兩張並排才放得下，不會有一張只露出一半。
              hasText ? images : timed(images, top: 0, limit: double.infinity),
            // 只傳了圖（上傳的路徑已經換成上面的縮圖）時沒有文字，不畫空的泡泡。待插入的較淡（`.chat-user.is-pending .bubble`）。
            if (hasText)
              timed(
                top: padding.top,
                GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  excludeFromSemantics: true,
                  onTap: touch && canAct ? () => setState(() => _showActions = !_showActions) : null,
                  onSecondaryTapUp: touch ? null : (details) => _openContextMenu(details.globalPosition),
                  child: _Faded(
                    faded: pending != null,
                    child: _FlashRing(
                      at: widget.flash,
                      // 主題的掛勾樣式（`[data-part="bubble-user"]`，插入當前回合的是 queued）：底、框、圓角、陰影、字色；寫在
                      // 氣泡上的 --selection-bg 是選字的底色（網頁端的 ::selection 照它）。
                      child: ThemePart(
                        part: 'bubble-user',
                        states: {if (isSteer) 'queued'},
                        effects: false,
                        builder: (context, part) {
                          final shadows = TapTheme.of(context).shadows;
                          // 四個角一樣圓，照主題的 --radius-lg（官方 12）。
                          final radius = BorderRadius.circular(math.max(0, TapSizes.radiusLg));
                          final fg = part.textColor(inherited: c.bubbleFg) ?? c.bubbleFg;
                          final style = PartText.style(
                            part,
                            ChatText.style(context, height: _bubbleLine, weight: FontWeight.w500, color: fg),
                          );
                          final selection = part.custom['--selection-bg'];
                          final measured = _measureClamped(
                            text: item.text,
                            style: style,
                            maxWidth: math.max(0, maxWidth - padding.horizontal),
                            lines: widget.lines,
                            textDirection: Directionality.of(context),
                            textScaler: MediaQuery.textScalerOf(context),
                          );
                          final long = measured.overflow && !widget.pinned;
                          final clamped = long && !widget.open;
                          final fade = part.isEmpty ? _opaqueFade(c.bubble) : null;
                          final textWidget = widget.pinned
                              ? Text(
                                  item.text.trim().isEmpty ? '附图 ${item.images ?? 1} 张' : pinText(item.text),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: style,
                                )
                              : pending != null
                              ? Text(
                                  item.text,
                                  maxLines: clamped ? widget.lines : null,
                                  overflow: clamped ? TextOverflow.clip : null,
                                  style: style,
                                )
                              : _findable(
                                  context,
                                  item.key,
                                  item.text,
                                  style,
                                  Text(
                                    item.text,
                                    maxLines: clamped ? widget.lines : null,
                                    overflow: clamped ? TextOverflow.clip : null,
                                    style: style,
                                  ),
                                );
                          return DefaultSelectionStyle.merge(
                            selectionColor: selection == null ? null : cssColorOf(selection, dark: part.dark),
                            child: Container(
                              padding: padding,
                              // 陰影照主題（`.bubble` 的 `box-shadow: var(--bubble-shadow)`，官方是 none）。
                              decoration: part.isEmpty
                                  ? insetBox(
                                      BoxDecoration(
                                        color: c.bubble,
                                        borderRadius: radius,
                                        boxShadow: shadows.bubbleShadow.orNull,
                                      ),
                                      shadows.bubbleInset,
                                    )
                                  : PartSurface(
                                      part,
                                      color: c.bubble,
                                      radius: radius,
                                      shadows: shadows.bubbleShadow.orNull,
                                      inset: shadows.bubbleInset,
                                      current: fg,
                                    ).decoration(context),
                              child: _withExpandToggle(
                                content: textWidget,
                                overflow: long,
                                open: widget.open,
                                fade: fade,
                                toggle: _Toggle(
                                  open: widget.open,
                                  color: c.bubbleLink,
                                  onTap: widget.onToggle,
                                  inline: clamped && fade != null,
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                ),
              ),
            // 插入前這一輪就已結束、改成新的一輪送出的那則：底下以淡色註明（`.bubble-meta.is-late`）。
            if (widget.late && !isSteer && pending == null) ...[
              SizedBox(height: 4 * k),
              _BubbleMeta(icon: TapIcon.zap, text: '插入前这一轮已经结束，作为新的一轮发送', color: c.mutedFg),
            ],
            // 尚未出現在紀錄裡的待落地氣泡（直接送出或 ⚡ 插入）：底下顯示對應圖示與狀態文字。
            if (pending != null) ...[
              SizedBox(height: 4 * k),
              _BubbleMeta(icon: widget.pendingIcon, text: pending, color: widget.pendingBrand ? c.brand : c.mutedFg),
            ] else if ((isSteer || pictures) && !widget.pinned) ...[
              // 還沒寫進紀錄的（排隊中的）沒有縮圖，寫「附图 N 张」；中途插入的寫「插入当前回合」（`.chat-user.is-queued
              // .bubble-meta` 是品牌色，跟「附图」寫在同一行時也是）。
              SizedBox(height: 4 * k),
              _BubbleMeta(
                icon: pictures ? TapIcon.image : TapIcon.zap,
                text: pictures ? '附图 ${item.images} 张' : '插入当前回合',
                color: isSteer ? c.brand : c.mutedFg,
                then: pictures && isSteer ? (icon: TapIcon.zap, text: '插入当前回合') : null,
              ),
            ],
            // 觸控點擊氣泡切換展開操作條；滑鼠移入時於下方縫隙覆蓋顯示，避免移出氣泡時下方回覆跳動。
            if (touch && actionStrip != null)
              Padding(
                padding: EdgeInsets.only(top: 3 * k, right: 2 * k),
                child: actionStrip,
              ),
          ],
        );
        final hasOverlay = !touch && canAct && Overlay.maybeOf(context) != null;
        // 往右多出泡泡自己的內距：泡泡裡的字跟正文同一條右緣。
        return Outset(
          right: chatOutset(context),
          child: Align(
            alignment: Alignment.centerRight,
            child: !hasOverlay
                ? column
                : FloatPortal.layoutBuilder(
                    controller: _portal,
                    overlayChildBuilder: (overlayContext, info) =>
                        _buildHoverOverlay(overlayContext, info, k: k, maxWidth: maxWidth, actionStrip: actionStrip),
                    child: MouseRegion(
                      onEnter: (_) => _updateHover(bubble: true),
                      onExit: (_) => _updateHover(bubble: false),
                      child: column,
                    ),
                  ),
          ),
        );
      },
    );
  }
}

/// 出現時淡入（`.chat-user.is-pending` 的 `animation: fade-in 200ms var(--ease) both`）。
class _FadeIn extends StatefulWidget {
  const _FadeIn({required this.child});

  final Widget child;

  @override
  State<_FadeIn> createState() => _FadeInState();
}

class _FadeInState extends State<_FadeIn> with SingleTickerProviderStateMixin {
  late final _fade = AnimationController(vsync: this, duration: TapMotion.normal)..forward();
  late final _opacity = CurvedAnimation(parent: _fade, curve: tapEase);

  @override
  void dispose() {
    _opacity.dispose();
    _fade.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      FadeTransition(opacity: _opacity, alwaysIncludeSemantics: true, child: widget.child);
}

/// 待插入的泡泡較淡（`.chat-user.is-pending .bubble` 的 opacity 0.6）；其他的照原樣畫。
class _Faded extends StatelessWidget {
  const _Faded({required this.faded, required this.child});

  final bool faded;
  final Widget child;

  @override
  Widget build(BuildContext context) => faded ? Opacity(opacity: 0.6, child: child) : child;
}

/// 泡泡底下那一行（`.bubble-meta`：11.5 × 縮放的字、圖示 12、間隔 4，固定的 CSS 像素滑鼠操作時乘 desktopPx）：放不下時字
/// 換行。[then] 是接在同一行後面的第二段（「附图 N 张」後面的「插入当前回合」）；整行同一個顏色（圖示跟著字色）。
class _BubbleMeta extends StatelessWidget {
  const _BubbleMeta({required this.icon, required this.text, required this.color, this.then});

  final TapIcon icon;
  final String text;
  final Color color;
  final ({TapIcon icon, String text})? then;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final style = TapText.sans(10.6786, color: color);
    final then = this.then;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        TapIconView(icon, size: 12 * k, color: color),
        SizedBox(width: 4 * k),
        Flexible(child: Text(text, style: style)),
        if (then != null) ...[
          SizedBox(width: 4 * k),
          TapIconView(then.icon, size: 12 * k, color: color),
          SizedBox(width: 4 * k),
          Flexible(child: Text(then.text, style: style)),
        ],
      ],
    );
  }
}

/// 跳過來要標示的那一步：哪一步、什麼時候跳的、掛在它上面的 key（捲過去時找它）。
typedef _StepMark = ({String step, int at, GlobalKey anchor});

/// 跳過來的那一則亮一圈（flash-ring）：外面 3 的品牌色光圈（50%），前 35% 的時間不動，之後到 1.6 秒淡掉。
class _FlashRing extends StatefulWidget {
  const _FlashRing({required this.at, required this.child});

  final int? at;
  final Widget child;

  @override
  State<_FlashRing> createState() => _FlashRingState();
}

class _FlashRingState extends State<_FlashRing> with SingleTickerProviderStateMixin {
  late final _ring = AnimationController(vsync: this, duration: const Duration(milliseconds: 1600));

  @override
  void initState() {
    super.initState();
    _start();
  }

  @override
  void didUpdateWidget(_FlashRing old) {
    super.didUpdateWidget(old);
    if (old.at != widget.at) _start();
  }

  void _start() {
    final at = widget.at;
    if (at == null) return;
    // 剛跳過來（1.6 秒內）才亮：清單捲回來重畫時不再亮一次。
    final since = DateTime.now().millisecondsSinceEpoch - at;
    if (since >= 1600) return;
    _ring.forward(from: since / 1600);
  }

  @override
  void dispose() {
    _ring.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return AnimatedBuilder(
      animation: _ring,
      child: widget.child,
      builder: (context, child) {
        final t = _ring.value;
        final strength = !_ring.isAnimating || t >= 1
            ? 0.0
            : t <= 0.35
            ? 1.0
            : 1 - tapEase.transform((t - 0.35) / 0.65);
        if (strength <= 0) return child!;
        return DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(TapSizes.radiusLg),
            boxShadow: [BoxShadow(color: c.brand.withValues(alpha: 0.5 * strength), spreadRadius: 3)],
          ),
          child: child,
        );
      },
    );
  }
}

/// 斜杠命令（`.chat-command code`）：靠右的淡紫膠囊。
class _CommandPill extends StatelessWidget {
  const _CommandPill(this.item);

  final CommandItem item;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return Align(
      alignment: Alignment.centerRight,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
        decoration: BoxDecoration(color: c.brandSoft, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
        child: _findable(
          context,
          item.key,
          commandText(item),
          TapText.mono(11.6071, height: 17.4107, color: c.brand),
          Text(commandText(item), style: TapText.mono(11.6071, height: 17.4107, color: c.brand)),
        ),
      ),
    );
  }
}

/// 命令的輸出（`.code.is-output.is-term`）：終端的配色，6 行以上收起來。
class _OutputBlock extends StatelessWidget {
  const _OutputBlock({required this.item, required this.open, required this.onToggle});

  final OutputItem item;
  final bool open;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final c = codeTones(TapTheme.colorsOf(context), dark: TapTheme.of(context).dark);
    final style = TapText.mono(11.1429, height: 17.2714, color: c.codeFg);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: c.codeBg,
        borderRadius: BorderRadius.circular(TapSizes.radiusSm),
        border: Border.all(color: c.codeBorder),
      ),
      child: LayoutBuilder(
        builder: (context, box) {
          final measured = _measureClamped(
            text: item.text,
            style: style,
            maxWidth: box.maxWidth,
            lines: 6,
            textDirection: Directionality.of(context),
            textScaler: MediaQuery.textScalerOf(context),
          );
          final long = measured.overflow;
          final clamped = long && !open;
          // 命令輸出：選字整段在裡面時，引用照原樣包在 ``` 裡。
          final content = QuoteCode(
            text: item.text,
            child: _findable(
              context,
              item.key,
              item.text,
              style,
              Text(item.text, maxLines: clamped ? 6 : null, overflow: clamped ? TextOverflow.clip : null, style: style),
            ),
          );
          final fade = _opaqueFade(c.codeBg);
          return _withExpandToggle(
            content: content,
            overflow: long,
            open: open,
            fade: fade,
            toggle: _Toggle(
              open: open,
              color: c.hlKeyword,
              onTap: onToggle,
              height: 17.2714,
              inline: clamped && fade != null,
            ),
          );
        },
      ),
    );
  }
}

/// CLI 的回覆（`.chat-assistant`）。畫回覆的 [reply] 在 [ReplyOrigin] 底下：回覆裡點了檔案時照它找相對路徑。
class _Reply extends StatelessWidget {
  const _Reply({
    required this.tables,
    required this.block,
    required this.streaming,
    required this.text,
    this.image,
    this.reply,
    this.uuid,
    this.cwd,
    this.onFileAt,
  });

  /// 表格的排序與圖表記在這裡，照這一則的 [block]；[streaming] 是這一則還可能再長，最後那張表格先不提供操作。
  final MarkdownTableMemory tables;
  final String block;
  final bool streaming;
  final String text;
  final MarkdownImageBuilder? image;
  final Widget Function(String text, MarkdownImageBuilder? image)? reply;
  final String? uuid;
  final String? cwd;
  final void Function(String path, int? line, int? endLine)? onFileAt;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return ReplyOrigin(
      uuid: uuid,
      cwd: cwd,
      onFileAt: onFileAt,
      child: MarkdownTableScope(
        memory: tables,
        block: block,
        streaming: streaming,
        child: reply?.call(text, image) ?? Text(text, style: ChatText.style(context, height: 1.6, color: c.fg)),
      ),
    );
  }
}

/// 流式輸出過程中附於最新回覆下方的輕量操作條：無須等回合結束即可複製已生成內容或分段複製。
class _StreamingCopyBar extends StatefulWidget {
  const _StreamingCopyBar({required this.text});

  final String text;

  @override
  State<_StreamingCopyBar> createState() => _StreamingCopyBarState();
}

class _StreamingCopyBarState extends State<_StreamingCopyBar> {
  var _copied = false;
  Timer? _timer;

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.text));
    if (!mounted) return;
    _timer?.cancel();
    setState(() => _copied = true);
    _timer = Timer(const Duration(milliseconds: 1500), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final k = cssPx(context);

    Widget button({required TapIcon icon, required String label, required VoidCallback onTap, Color? tint}) {
      final fg = tint ?? c.mutedFg;
      return TouchHitPad(
        minWidth: touch ? 44 : 0,
        minHeight: touch ? 36 : 0,
        child: FocusTap(
          onTap: onTap,
          radius: TapSizes.radiusSm,
          unit: k,
          child: Semantics(
            button: true,
            container: true,
            label: label,
            onTap: onTap,
            excludeSemantics: true,
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              child: NoSelectTap(
                behavior: HitTestBehavior.opaque,
                onTap: onTap,
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 4 * k),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 4 * k,
                    children: [
                      TapIconView(icon, size: 12.5 * k, color: fg),
                      Text(
                        label,
                        maxLines: 1,
                        softWrap: false,
                        style: TapText.sans(11.1429, height: 15, weight: FontWeight.w500, color: fg),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: EdgeInsets.only(top: 6 * k),
      child: Transform.translate(
        offset: Offset(-6 * k, 0),
        child: Wrap(
          spacing: 6 * k,
          runSpacing: 2 * k,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            button(
              icon: _copied ? TapIcon.check : TapIcon.copy,
              label: _copied ? '已复制' : '复制已生成内容',
              tint: _copied ? c.success : c.mutedFg,
              onTap: _copy,
            ),
            button(
              icon: TapIcon.layers,
              label: '分段复制',
              onTap: () => showChatCopySheet(context, markdown: widget.text, title: '分段复制已生成内容'),
            ),
          ],
        ),
      ),
    );
  }
}

/// 一則回覆在紀錄裡那一行的 uuid 與寫下它時 CLI 的工作目錄（網頁端 Conversation.tsx 的 Markdown 給 onPreview 的 uuid、cwd）：
/// 回覆裡點了檔案時，相對路徑照它向伺服器問實際在哪（`POST /sessions/{id}/locate`）。計畫（PlanItem）沒有，照原本的路徑打開。
class ReplyOrigin extends InheritedWidget {
  const ReplyOrigin({super.key, this.uuid, this.cwd, this.onFileAt, required super.child});

  final String? uuid;
  final String? cwd;
  final void Function(String path, int? line, int? endLine)? onFileAt;

  static ReplyOrigin? of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<ReplyOrigin>();

  @override
  bool updateShouldNotify(ReplyOrigin oldWidget) =>
      oldWidget.uuid != uuid || oldWidget.cwd != cwd || oldWidget.onFileAt != onFileAt;
}

/// 一段思考（`.chat-thought`）：思考一秒以上時一行「思考了 Xs」小標，有內容時內容帶「·」接在下面（灰色）。照網頁端
/// Conversation.tsx 的 Thought：不到一秒的不寫時長（「思考了 0s」看起來像沒有思考），有內容、沒有時長時不寫小標，只有
/// 既沒時長也沒內容時寫「思考」。
class _Thought extends StatelessWidget {
  const _Thought(this.item, {required this.open, required this.onToggle, this.onFileAt});

  final ThoughtItem item;
  final bool open;
  final VoidCallback onToggle;
  final void Function(String path, int? line, int? endLine)? onFileAt;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final ms = item.ms;
    final text = normalizeThoughtText(item.text, title: item.title);
    final time = ms != null && ms >= 1000 ? '思考了 ${duration(ms)}' : null;
    final small = TapText.sans(11.1429, height: 17.2714, color: c.mutedFg);
    return Container(
      margin: const EdgeInsets.only(left: 4),
      padding: const EdgeInsets.fromLTRB(9, 1, 0, 1),
      decoration: BoxDecoration(
        border: Border(
          left: BorderSide(color: mix(c.borderStrong, 0.55, c.border, space: MixSpace.oklab), width: 2),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 2,
        children: [
          if (time != null || text.isEmpty)
            Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 5,
              children: [
                TapIconView(TapIcon.brain, size: 12, color: c.mutedFg),
                Text(time ?? '思考', style: small),
              ],
            ),
          if (text.isNotEmpty)
            _ProcessText(text, block: item.key, open: open, onToggle: onToggle, compact: true, onFileAt: onFileAt),
        ],
      ),
    );
  }
}

/// 做完的一輪收起來的過程（`.chat-work`）：一行小字，依固定順序列出做了幾次什麼與整輪用時；模型與思考強度平常放在滑過的
/// 說明裡，展開後寫在後面。
class _FoldRow extends StatelessWidget {
  const _FoldRow({
    required this.fold,
    required this.items,
    required this.answer,
    required this.images,
    required this.weave,
    required this.past,
    required this.open,
    required this.onToggle,
  });

  final WorkFold fold;
  final List<Item> items;

  /// 收起來之後的第一項（最後的回答）：標上它用的模型。
  final Item? answer;

  /// 收起來時裡面工具讀到的圖（`.chat-fold-images`，網頁端是清單的下一項：隔清單的間距，扣掉那一列的下外距 5）。
  final Widget? images;

  /// 帶子的染色；null 是不織（見 [Conversation.weave]）。
  final WeaveDyes? weave;

  /// 後面已經有下一句話：织线的帶子轉淡。
  final bool past;
  final bool open;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final used = _foldModel(answer, items);
    final ms = fold.ms;
    final summary = summarizeFoldItems(items);
    final quiet = quietFoldSummary(items);
    final time = ms != null && ms >= 1000 ? duration(ms) : null;
    final model = used == null ? null : [used.model, ?used.effort, if (used.fast) 'Fast'].join(' ');
    final row = TraceHead(
      open: open,
      onToggle: onToggle,
      label: _traceLabel(summary, time: time, model: model, quiet: quiet),
      tip: _traceTip(summary, model: model),
      children: [
        ..._traceSummary(context, summary, time: time, quiet: quiet),
        // 主題的掛勾樣式：模型名稱是 `[data-part="label"]`（`.work-model`）。
        if (open && model != null)
          Text(
            PartText.text(_labelPart(context), model),
            style: PartText.style(_labelPart(context), traceText(context)),
          ),
      ],
    );
    final images = this.images;
    final steps = [
      if (!open && weave != null)
        for (final item in items)
          if (item is StepsItem) ...item.steps.whereType<ToolStep>(),
    ];
    final woven = steps.length >= _Ribbon.least;
    if (images == null && !woven) return row;
    // 清單的間距（手機版 10、電腦版 12）扣掉那一行的下外距，縮圖列跟下面的回答隔得一樣遠。
    final gap = (UiScale.mobileOf(context) ? 10 : 12) - 5;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (woven) _Ribbon(steps, dyes: weave!, past: past, onTap: onToggle),
        row,
        if (images != null) ...[SizedBox(height: gap * cssPx(context)), images],
      ],
    );
  }
}

/// 步驟那一行的字：動作、失敗幾項、用時（`[data-part="time"]`，`.steps-time`）。一步都沒有的過程寫 [quiet]（思考與說明各
/// 幾段）。
List<Widget> _traceSummary(BuildContext context, StepSummary summary, {String? time, String quiet = ''}) => [
  Text(_traceActions(summary, quiet), style: traceText(context)),
  if (summary.failed > 0) _traceFailed(context, summary.failed),
  if (time != null)
    Text(PartText.text(_timePart(context), time), style: PartText.style(_timePart(context), traceText(context))),
];

/// 收著的時候也看得出有沒有失敗。
Widget _traceFailed(BuildContext context, int failed) => Text(
  '$failed 项失败',
  style: traceText(context, color: TapTheme.colorsOf(context).destructive, weight: FontWeight.w500),
);

String _traceActions(StepSummary summary, String quiet) => summary.actions.isNotEmpty
    ? summary.actions
    : quiet.isNotEmpty
    ? quiet
    : '工作过程';

/// 步驟那一行給讀屏的整句。
String _traceLabel(StepSummary summary, {String? time, String? model, String? doing, String quiet = ''}) => [
  ?doing,
  '${summary.actions.isEmpty ? '工作过程' : '步骤'}'
      '${summary.actions.isEmpty && quiet.isEmpty ? '' : '：${_traceActions(summary, quiet).replaceAll('\u3000', '、')}'}',
  if (summary.failed > 0) '${summary.failed} 项失败',
  if (time != null) '用时 $time',
  ?model,
].join('，');

/// 滑過步驟那一行浮出的說明：平常收起來的模型、步驟數與增減行數。
String _traceTip(StepSummary summary, {String? model}) => [
  ?model,
  if (summary.total > 0) '${summary.total} 个步骤',
  if (summary.added > 0 || summary.removed > 0) '+${summary.added} −${summary.removed}',
].join('　');

/// 一輪工作織成的帶子，對齊正文的左緣往右織。點它等於點下面那一列；讀屏讀那一列就夠了。
class _Ribbon extends StatefulWidget {
  const _Ribbon(this.steps, {required this.dyes, required this.onTap, this.live = false, this.past = false});

  /// 至少幾步才織：一兩步的帶子只是一小塊補丁，旁邊的文字已經說完了。
  static const least = 3;

  final List<Step> steps;
  final WeaveDyes dyes;
  final VoidCallback onTap;

  /// 還在織：新的一步從左往右長出來。
  final bool live;

  /// 之前的輪次：顏色轉淡，指標停在上面時恢復。
  final bool past;

  @override
  State<_Ribbon> createState() => _RibbonState();
}

class _RibbonState extends State<_Ribbon> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final px = cssPx(context), live = widget.live;
    final thread = 2.4 * px;
    return LayoutBuilder(
      builder: (context, box) {
        final woven = weaveRibbon(
          stitchesOf(widget.steps, live: live),
          widget.dyes,
          maxWarps: (box.maxWidth / thread).floor().clamp(12, 260),
        );
        final strip = TweenAnimationBuilder(
          tween: Tween<double>(end: widget.past && !_hover ? 1 : 0),
          duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : const Duration(milliseconds: 180),
          builder: (context, fade, _) =>
              YarnStrip(cells: woven.cells, signature: woven.signature, thread: thread, grow: live, fade: fade),
        );
        return Padding(
          padding: EdgeInsets.only(bottom: 7 * px),
          child: Align(
            alignment: Alignment.centerLeft,
            child: ExcludeSemantics(
              child: MouseRegion(
                onEnter: (_) => setState(() => _hover = true),
                onExit: (_) => setState(() => _hover = false),
                child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: widget.onTap, child: strip),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 收起來的那一輪用的模型與思考強度（web/src/Conversation.tsx 的 foldModel）：最後的回答寫的，沒有時看過程裡最後一則。
({String model, String? effort, bool fast})? _foldModel(Item? answer, List<Item> items) {
  AssistantItem? reply = answer is AssistantItem ? answer : null;
  if (reply?.model == null) {
    for (final item in items.reversed) {
      if (item is AssistantItem && item.model != null) {
        reply = item;
        break;
      }
    }
  }
  final model = turnModel(reply?.model);
  if (reply == null || model == null) return null;
  final effort = reply.effort;
  return (model: model, effort: effort == null ? null : (effortLabels[effort] ?? effort), fast: reply.fast == true);
}

/// 一段步驟（`.chat-steps`）：一行小字，點了展開成一塊逐條記錄（`.steps`）。還在進行的那一段，那一行寫目前的動作與這一輪
/// 已經用了多久。
class _Steps extends StatelessWidget {
  const _Steps({
    required this.item,
    required this.heads,
    required this.canCollapse,
    required this.open,
    required this.live,
    required this.images,
    required this.agents,
    required this.round,
    required this.onAgent,
    required this.tools,
    required this.groups,
    required this.onToggle,
    required this.onTool,
    required this.onGroup,
    required this.weave,
    this.maxRows,
    this.onShowAll,
    this.bare = false,
    this.doing,
    this.mark,
    this.onFileAt,
  });

  /// 跳過來要標示的那一步（在這一組裡時才有）。
  final _StepMark? mark;
  final void Function(String path, int? line, int? endLine)? onFileAt;
  final StepsItem item;
  final Map<String, BuildContext> heads;
  final bool canCollapse;
  final bool open;

  /// 自動展開時最多直接列出的最近列數；null 代表不限制（手動點開、搜尋命中或已點過「前面 N 步」）。
  final int? maxRows;
  final VoidCallback? onShowAll;

  /// 展開的過程裡的那一份記錄：上面已經有整輪的那一行，這裡不再重複一行。
  final bool bare;

  /// 這段步驟是進行中那一輪的最新一段：裡面的未完成工具轉圈、末尾命令組預設展開。
  final bool live;

  /// 還在進行時那一行寫什麼（目前的動作、從什麼時候起算）。
  final _Doing? doing;

  /// 帶子的染色；null 是不織（見 [Conversation.weave]）。
  final WeaveDyes? weave;

  /// 工具讀到的圖（步驟收起來時也顯示）。
  final Widget? images;

  /// 子代理，照開它的工具呼叫的 ID。
  final Map<String, Subagent> agents;
  final RoundState round;

  /// 點子代理卡片（看它的過程）。
  final ValueChanged<Subagent> onAgent;

  /// 展開的工具步驟、思考與長段；點過的命令組（照組的 key，沒點過的不在裡面）。
  final Set<String> tools;
  final Map<String, bool> groups;
  final ValueChanged<bool> onToggle;
  final ValueChanged<String> onTool;
  final void Function(String key, bool open) onGroup;

  @override
  Widget build(BuildContext context) {
    final mobile = UiScale.mobileOf(context);
    final k = cssPx(context);
    final steps = item.steps;
    final toolSteps = steps.whereType<ToolStep>().toList();
    final summary = summarizeSteps(toolSteps, live: live);
    final quiet = toolSteps.isEmpty ? quietFoldSummary([item]) : '';
    final times = [
      for (final step in steps) ...[step.at, if (step is ToolStep) step.result?.at],
    ].whereType<int>().toList();
    final span = times.length > 1 ? times.reduce(math.max) - times.reduce(math.min) : 0;
    final time = span >= 1000 ? duration(span) : null;
    final agentSteps = [
      for (final step in toolSteps)
        if (agentTools.contains(step.name)) step,
    ];
    final entries = groupCommands(steps);
    final sliced = open
        ? sliceStepEntries(
            entries,
            maxRows: maxRows,
            isGroupOpen: (index, group) => commandsOpen(
              kept: groups[group.key],
              latest: latestCommands(live: live, index: index, count: entries.length),
            ),
          )
        : (hiddenSteps: 0, entries: const <VisibleStepEntry>[]);
    final doing = this.doing;
    final touch = UiScale.touchOf(context);
    final head = TraceHead(
      open: open,
      live: doing != null,
      onToggle: () => onToggle(!open),
      label: _traceLabel(summary, time: doing == null ? time : null, doing: doing?.label, quiet: quiet),
      tip: _traceTip(summary),
      children: doing == null
          ? _traceSummary(context, summary, time: time, quiet: quiet)
          : [
              // 展開後目前的動作就在清單裡，這一行改寫到現在為止做了幾次什麼。
              if (open && summary.actions.isNotEmpty)
                Text(summary.actions, maxLines: 1, overflow: TextOverflow.ellipsis, style: traceText(context))
              else
                _DoingText(doing),
              if (summary.failed > 0) _traceFailed(context, summary.failed),
              if (doing.since case final since?) _doingElapsed(context, since),
            ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (weave case final dyes? when !bare && toolSteps.length >= _Ribbon.least)
          _Ribbon(toolSteps, dyes: dyes, live: live, onTap: () => onToggle(!open)),
        if (!bare)
          if (open && canCollapse) _Shown(id: item.key, shown: heads, child: head) else head,
        if (open)
          TracePanel(
            running: summary.running > 0,
            child: _StepListColumn(
              overflowHit: touch,
              spacing: touch ? 0 : 1,
              children: [
                if (sliced.hiddenSteps > 0 && onShowAll != null)
                  _EarlierStepsRow(count: sliced.hiddenSteps, onTap: onShowAll!),
                for (final (:index, :entry, :shownSteps) in sliced.entries)
                  switch (entry) {
                    CommandGroup() => _CommandRun(
                      entry: entry,
                      shownSteps: shownSteps,
                      live: live,
                      // 這一輪還在做、這是最新的一組（正在跑或剛跑完、下一步還沒來）：先展開，像終端一樣看得到一條一條在跑什麼。
                      latest: latestCommands(live: live, index: index, count: entries.length),
                      kept: groups[entry.key],
                      tools: tools,
                      onTool: onTool,
                      onToggle: (open) => onGroup(entry.key, open),
                      mark: mark,
                      onFileAt: onFileAt,
                    ),
                    SingleStep(:final step) => switch (step) {
                      ThinkingStep() => _ThinkingRow(
                        step,
                        expanded: tools.contains(step.key),
                        onToggle: () => onTool(step.key),
                        onFileAt: onFileAt,
                      ),
                      ToolStep() when agentTools.contains(step.name) => Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        child: _SubagentCard(
                          step: step,
                          live: live,
                          round: round,
                          agent: agents[step.id],
                          onOpen: onAgent,
                        ),
                      ),
                      ToolStep() => _ToolRow(
                        step: step,
                        live: live,
                        tools: tools,
                        onTool: onTool,
                        mark: mark,
                        onFileAt: onFileAt,
                      ),
                    },
                  },
              ],
            ),
          ),
        // 步驟收起來時，開子代理的那幾步照樣列出卡片（`.steps.subagent-strip`）：子代理是一大段工作，不該藏起來。
        if (!open && agentSteps.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(0, 4, 0, 2),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: (mobile ? 8 : 6) * k,
              children: [
                for (final step in agentSteps)
                  _SubagentCard(step: step, live: live, round: round, agent: agents[step.id], onOpen: onAgent),
              ],
            ),
          ),
        if (images != null) Padding(padding: const EdgeInsets.only(top: 4), child: images),
      ],
    );
  }
}

/// 進行中的那一行寫什麼：目前的動作（[verb] 是動詞，[object] 是對象，[code] 時是命令或路徑）與這一輪從什麼時候開始。
typedef _Doing = ({String verb, String object, bool code, bool shell, int? since, String label});

/// 進行中那一行的動作：動詞與對象寫在一起，放不下時省略後面。
class _DoingText extends StatelessWidget {
  const _DoingText(this.doing);

  final _Doing doing;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final code = traceCode(context);
    return Text.rich(
      TextSpan(
        children: [
          TextSpan(text: doing.verb),
          if (doing.object.isNotEmpty) ...[
            const TextSpan(text: '  '),
            if (doing.shell)
              TextSpan(style: code, children: shellSpans(doing.object, c))
            else
              TextSpan(
                text: doing.object,
                style: doing.code ? code : TextStyle(color: c.fg2),
              ),
          ],
        ],
      ),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: traceText(context),
    );
  }
}

/// 這一輪已經用了多久（`[data-part="time"]`，`.live-time`）。
Widget _doingElapsed(BuildContext context, int since) => TraceElapsed(
  since: since,
  builder: (context, text) =>
      Text(PartText.text(_timePart(context), text), style: PartText.style(_timePart(context), traceText(context))),
);

/// 開子代理的那一步（`.subagent-card`，web/src/Conversation.tsx 的 SubagentCard）：類型、狀態、說明、用了幾次工具與
/// 跑了多久，右邊「查看过程」。對不上子代理的紀錄時（舊的會話）照樣顯示說明與狀態，只是不能點。
class _SubagentCard extends StatefulWidget {
  const _SubagentCard({
    required this.step,
    required this.live,
    required this.round,
    required this.agent,
    required this.onOpen,
  });

  final ToolStep step;
  final bool live;
  final RoundState round;
  final Subagent? agent;
  final ValueChanged<Subagent> onOpen;

  @override
  State<_SubagentCard> createState() => _SubagentCardState();
}

class _SubagentCardState extends State<_SubagentCard> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final agent = widget.agent;
    final state = agent?.state ?? fallbackState(widget.step, live: widget.live, round: widget.round);
    final running = state == SubagentState.running;
    final description = widget.step.summary.isNotEmpty ? widget.step.summary : agent?.description ?? '';
    final open = agent != null;
    final meta = TapText.sans(
      10.6786,
      height: 14.4161,
      color: c.mutedFg,
    ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
    final card = Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: open && _hover ? c.muted : c.bg,
        border: Border.all(color: running ? mix(c.brand, 0.35, c.border) : c.border),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd),
      ),
      child: Row(
        spacing: 10,
        children: [
          Container(
            width: 28,
            height: 28,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: c.brand.withValues(alpha: 0.11),
              borderRadius: BorderRadius.circular(TapSizes.radiusSm),
            ),
            child: TapIconView(TapIcon.bot, size: 15, color: c.brand),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 2,
              children: [
                Row(
                  spacing: 8,
                  children: [
                    Flexible(
                      child: Text(
                        agent == null ? '子代理' : agentTitle(agent),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(12.0714, height: 16.2964, weight: FontWeight.w600, color: c.fg),
                      ),
                    ),
                    SubagentStatePill(state: state),
                  ],
                ),
                if (description.isNotEmpty)
                  // 搜尋只算工具呼叫寫的說明（子代理清單給的說明不在紀錄裡，不算）。
                  widget.step.summary.isEmpty
                      ? Text(
                          description,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(12.0714, height: 17.5036, color: c.fg2),
                        )
                      : _findable(
                          context,
                          '${widget.step.key}:s',
                          description,
                          TapText.sans(12.0714, height: 17.5036, color: c.fg2),
                          Text(
                            description,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TapText.sans(12.0714, height: 17.5036, color: c.fg2),
                          ),
                        ),
                if (agent != null)
                  running
                      ? _AgentElapsed(agent: agent, style: meta)
                      : Text(_agentMeta(agent, clock.now().millisecondsSinceEpoch), style: meta),
              ],
            ),
          ),
          if (open)
            Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 2,
              children: [
                Text('查看过程', style: TapText.sans(11.6071, height: 15.6696, color: c.brand)),
                TapIconView(TapIcon.chevronRight, size: 14, color: c.brand),
              ],
            ),
        ],
      ),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: FocusTap(
        onTap: open ? () => widget.onOpen(agent) : null,
        radius: TapSizes.radiusLg,
        child: Semantics(
          button: open,
          enabled: open,
          label: open ? '查看子代理的过程：$description' : null,
          excludeSemantics: open,
          child: MouseRegion(
            cursor: open ? SystemMouseCursors.click : MouseCursor.defer,
            onEnter: (_) => setState(() => _hover = true),
            onExit: (_) => setState(() => _hover = false),
            child: NoSelectTap(
              behavior: HitTestBehavior.opaque,
              onTap: open ? () => widget.onOpen(agent) : null,
              child: card,
            ),
          ),
        ),
      ),
    );
  }
}

/// 卡片下面那一行：「N 次工具 · 跑了多久」（跑不到一秒不寫）。時間用 clock 套件（測試裡跟著假的時間走）。
String _agentMeta(Subagent agent, int now) {
  final elapsed = agentElapsed(agent, now);
  return '${agent.tools} 次工具${elapsed >= 1000 ? ' · ${duration(elapsed)}' : ''}';
}

/// 還在跑的子代理那一行：只有這一小段每秒更新（卡片本身不重畫）。
class _AgentElapsed extends StatefulWidget {
  const _AgentElapsed({required this.agent, required this.style});

  final Subagent agent;
  final TextStyle style;

  @override
  State<_AgentElapsed> createState() => _AgentElapsedState();
}

class _AgentElapsedState extends State<_AgentElapsed> {
  late final Timer _clock = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));

  @override
  void initState() {
    super.initState();
    _clock;
  }

  @override
  void dispose() {
    _clock.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      Text(_agentMeta(widget.agent, clock.now().millisecondsSinceEpoch), style: widget.style);
}

/// 路徑中間省略元件：優先保留首段目錄與尾端檔名（如 `app/…/conversation.dart`），避免窄屏只剩目錄前綴。
class _MiddleEllipsisPath extends StatelessWidget {
  const _MiddleEllipsisPath(this.path, {required this.style});

  final String path;
  final TextStyle style;

  bool _fits(String text, double maxWidth, TextDirection dir, TextScaler scaler) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      maxLines: 1,
      textDirection: dir,
      textScaler: scaler,
    )..layout();
    final fits = painter.width <= maxWidth + 0.5;
    painter.dispose();
    return fits;
  }

  @override
  Widget build(BuildContext context) {
    final slash = lastSeparatorIndex(path);
    if (slash <= 0 || slash >= path.length - 1) {
      return Text(path, maxLines: 1, overflow: TextOverflow.ellipsis, style: style);
    }
    final sep = pathSeparator(path);
    return LayoutBuilder(
      builder: (context, box) {
        final maxWidth = box.maxWidth;
        if (!maxWidth.isFinite || maxWidth <= 0) {
          return Text(path, maxLines: 1, overflow: TextOverflow.ellipsis, style: style);
        }
        final dir = Directionality.of(context);
        final scaler = MediaQuery.textScalerOf(context);
        if (_fits(path, maxWidth, dir, scaler)) {
          return Text(path, maxLines: 1, softWrap: false, style: style);
        }
        final folder = path.substring(0, slash);
        final file = path.substring(slash + 1);
        final parts = folder.split(RegExp(r'[\\/]+'));
        final lead = folder.startsWith('/')
            ? (parts.length > 1 && parts[1].isNotEmpty ? '/${parts[1]}' : '')
            : (folder.startsWith(r'\\')
                  ? (parts.length > 1 && parts[1].isNotEmpty ? '\\\\${parts[1]}' : '')
                  : parts.first);
        if (lead.isNotEmpty) {
          final candidate = '$lead$sep…$sep$file';
          if (_fits(candidate, maxWidth, dir, scaler)) {
            return Text(candidate, maxLines: 1, softWrap: false, style: style);
          }
        }
        return Text('…$sep$file', maxLines: 1, overflow: TextOverflow.ellipsis, style: style);
      },
    );
  }
}

/// 步驟的動詞：MCP 的工具寫伺服器名稱，其他照 [toolLabel]。
String _toolVerb(ToolStep step) {
  if (!step.name.startsWith('mcp__')) return toolLabel(step.name);
  final server = step.summary.split(' · ').first;
  return server.isEmpty ? 'MCP' : server;
}

/// 步驟的圖示（web/src/Conversation.tsx 的 ICONS、iconFor）。
TapIcon _toolIcon(String name) => switch (name) {
  'Read' => TapIcon.fileText,
  'Edit' || 'MultiEdit' || 'Write' || 'NotebookEdit' => TapIcon.filePen,
  'Bash' || 'BashOutput' => TapIcon.squareTerminal,
  'Grep' || 'WebSearch' => TapIcon.search,
  'Glob' => TapIcon.folderSearch,
  'WebFetch' => TapIcon.globe,
  'Agent' || 'Task' => TapIcon.bot,
  'Skill' => TapIcon.sparkles,
  _ => name.startsWith('mcp__') ? TapIcon.puzzle : TapIcon.wrench,
};

/// 一個工具步驟（`.step-row`）：圖示、動詞、CLI 寫的說明、摘要（等寬、淡一點），右邊是增刪行數或轉圈、失敗。還在跑的
/// （`.step.is-running`）動詞與轉圈是強調色。
class _ToolRow extends StatelessWidget {
  const _ToolRow({
    required this.step,
    required this.live,
    required this.tools,
    required this.onTool,
    this.mark,
    this.onFileAt,
  });

  final _StepMark? mark;
  final void Function(String path, int? line, int? endLine)? onFileAt;
  final ToolStep step;
  final bool live;

  /// 展開的工具步驟與它展開後的長結果（`<步驟>:result`）；點了切換其中一個。
  final Set<String> tools;
  final ValueChanged<String> onTool;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final dark = TapTheme.of(context).dark;
    final touch = UiScale.touchOf(context);
    final result = step.result;
    final mcp = step.name.startsWith('mcp__');
    final label = mcp
        ? (step.summary.split(' · ').first.isEmpty ? 'MCP' : step.summary.split(' · ').first)
        : toolLabel(step.name);
    final summary = toolSummary(step);
    final isPathSummary = step.name != 'Bash' && hasPathSeparator(summary) && !summary.contains('\n');
    // 改動檔案的那一步（編輯、寫入）展開看這次的改動（網頁端 ToolRow 的 expandable 算 `result.diff`）。
    final diff = result?.diff ?? const <Hunk>[];
    final expandable =
        _stepProse(step) != null ||
        (result?.text ?? '').isNotEmpty ||
        diff.isNotEmpty ||
        step.name == 'Bash' ||
        (step.detail ?? '').isNotEmpty;
    final state = result == null ? (live ? 'running' : 'unknown') : (result.ok ? 'done' : 'error');
    final spent = stepDurationMs(step);
    final edit = editTools.contains(step.name);
    final text = TapText.sans(11.1429, height: 15.0429, color: c.fg2);
    final monoSummary = TapText.mono(10.2143, height: 13.7893, color: c.mutedFg);
    final description = step.description;
    final open = tools.contains(step.key);
    // 搜尋中，展開後的命令、改動或結果有符合處就展開。
    final shown =
        expandable &&
        (open ||
            _hit(context, toolDetail(step) ?? '') ||
            _hit(context, diffText(diff)) ||
            _hit(context, result?.text ?? ''));
    // 讀寫檔案的步驟，摘要就是路徑：後面「预览」；寫出網頁（.html）的再加「标注」，省得先開預覽再找標注（網頁端 ToolRow）。
    final files = StepFiles.of(context);
    final file = files?.onPreview != null && _fileTools.contains(step.name)
        ? previewPath(step.summary, strict: false)
        : null;
    final preview = file == null ? null : () => files!.onPreview!(file, step.uuid, step.cwd);
    final annotate =
        file != null && files?.onAnnotate != null && RegExp(r'\.html?$', caseSensitive: false).hasMatch(file)
        ? () => files!.onAnnotate!(file, step.uuid, step.cwd)
        : null;
    final rowBg = switch (state) {
      'running' => mix(c.brand, dark ? 0.15 : 0.08, const Color(0x00000000), space: MixSpace.oklab),
      'error' => mix(c.destructive, dark ? 0.14 : 0.06, const Color(0x00000000), space: MixSpace.oklab),
      _ => null,
    };
    final iconColor = switch (state) {
      'running' => c.brand,
      'error' => c.destructive,
      _ => c.mutedFg,
    };
    final labelColor = state == 'running' ? c.brand : null;
    final row = _StepListColumn(
      overflowHit: touch,
      children: [
        // 一列是一顆按鈕（網頁端的 `<button class="step-row">`：aria-expanded 寫展開與否，不能展開的是停用的），自己一個
        // 節點、名稱是這一列的字。只靠 GestureDetector 時沒有按鈕與展開的語意：網頁版的語意層裡每一列都沒有
        // aria-expanded，右邊有「失败」圖示的那一列連按鈕都不是（role=group）。
        _StepLine(
          preview: preview == null ? null : (label: '预览 $file', run: preview),
          annotate: annotate == null ? null : (label: '标注 $file', run: annotate),
          row: FocusTap(
            onTap: expandable ? () => onTool(step.key) : null,
            radius: TapSizes.radiusSm,
            child: Semantics(
              container: true,
              button: true,
              enabled: expandable,
              expanded: expandable ? shown : null,
              child: NoSelectTap(
                behavior: HitTestBehavior.opaque,
                onTap: expandable ? () => onTool(step.key) : null,
                child: Container(
                  constraints: BoxConstraints(minHeight: touch ? 26 : 22 * 13 / 14),
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: rowBg == null
                      ? null
                      : BoxDecoration(color: rowBg, borderRadius: BorderRadius.circular(TapSizes.radiusSm)),
                  child: Row(
                    children: [
                      TapIconView(_toolIcon(step.name), size: 13, color: iconColor),
                      const SizedBox(width: 6),
                      Text(
                        label,
                        style: text.copyWith(
                          fontWeight: state == 'running' || state == 'error' ? FontWeight.w600 : FontWeight.w500,
                          color: labelColor,
                        ),
                      ),
                      // CLI 寫的說明（`.step-desc`）先寫完整，命令淡一點接在後面、佔掉剩下的寬度（`.step-summary.is-secondary`：
                      // flex 1 1 0，至少 3 個字寬），放不下時先縮說明；右邊的轉圈、失敗貼著右緣。搜尋中有符合處的說明、摘要整段
                      // 換行顯示，標示才看得到（`.step-row.is-hit .step-summary`）。
                      if (description != null && description.isNotEmpty || summary.isNotEmpty) ...[
                        const SizedBox(width: 6),
                        Expanded(
                          child: switch ((
                            description != null && description.isNotEmpty
                                ? _findable(
                                    context,
                                    '${step.key}:d',
                                    description,
                                    text,
                                    Text(description, maxLines: 1, overflow: TextOverflow.ellipsis, style: text),
                                  )
                                : null,
                            summary.isNotEmpty
                                ? _findable(
                                    context,
                                    '${step.key}:s',
                                    summary,
                                    monoSummary,
                                    spans: step.name == 'Bash' ? shellSpans(summary, c) : null,
                                    isPathSummary
                                        ? _MiddleEllipsisPath(summary, style: monoSummary)
                                        : Text.rich(
                                            TextSpan(
                                              children: step.name == 'Bash'
                                                  ? shellSpans(summary, c)
                                                  : [TextSpan(text: summary)],
                                            ),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: monoSummary,
                                          ),
                                  )
                                : null,
                          )) {
                            (final said?, final command?) => LayoutBuilder(
                              builder: (context, box) => Row(
                                children: [
                                  ConstrainedBox(
                                    constraints: BoxConstraints(maxWidth: math.max(0, box.maxWidth - 6 - 3 * 10.2143)),
                                    child: said,
                                  ),
                                  const SizedBox(width: 6),
                                  Expanded(child: Opacity(opacity: 0.75, child: command)),
                                ],
                              ),
                            ),
                            (final said?, null) => said,
                            (null, final command?) => command,
                            (null, null) => const SizedBox.shrink(),
                          },
                        ),
                      ] else
                        const Spacer(),
                      if (edit &&
                          result != null &&
                          result.ok &&
                          ((result.added ?? 0) > 0 || (result.removed ?? 0) > 0)) ...[
                        const SizedBox(width: 6),
                        Text(
                          '+${result.added ?? 0}',
                          style: TapText.sans(
                            10.2143,
                            weight: FontWeight.w500,
                            color: c.success,
                          ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                        ),
                        const SizedBox(width: 5),
                        Text(
                          '−${result.removed ?? 0}',
                          style: TapText.sans(
                            10.2143,
                            weight: FontWeight.w500,
                            color: c.destructive,
                          ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                        ),
                      ],
                      if (state == 'done' && spent != null && spent >= 1000) ...[
                        const SizedBox(width: 6),
                        ExcludeSemantics(
                          child: Text(
                            duration(spent),
                            style: TapText.sans(
                              10.2143,
                              height: 13.7893,
                              color: c.mutedFg,
                            ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                          ),
                        ),
                      ],
                      if (state == 'running') ...[
                        if (step.at case final at?)
                          ExcludeSemantics(
                            child: TraceElapsed(
                              since: at,
                              builder: (context, text) => Padding(
                                padding: const EdgeInsets.only(left: 6),
                                child: Text(
                                  text,
                                  style: TapText.sans(
                                    10.2143,
                                    height: 13.7893,
                                    weight: FontWeight.w500,
                                    color: c.brand,
                                  ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                                ),
                              ),
                            ),
                          ),
                        const SizedBox(width: 6),
                        Semantics(
                          label: '执行中',
                          child: Spinner(size: 14, color: c.brand),
                        ),
                      ],
                      if (state == 'error') ...[
                        const SizedBox(width: 6),
                        Semantics(
                          label: '失败',
                          child: TapIconView(TapIcon.circleAlert, size: 14, stroke: 2, color: c.destructive),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
        if (shown)
          _StepDetail(
            step,
            tools: tools,
            onTool: onTool,
            onPreview: UiScale.mobileOf(context) ? null : preview,
            onFileAt: onFileAt,
          ),
      ],
    );
    final mark = this.mark;
    if (mark == null || mark.step != step.key) return row;
    return KeyedSubtree(
      key: mark.anchor,
      child: _FlashRing(at: mark.at, child: row),
    );
  }
}

/// 讀寫檔案的工具（網頁端 Conversation.tsx 的 FILE_TOOLS）：摘要是路徑，可以預覽。
const _fileTools = {'Read', 'Write', 'Edit', 'MultiEdit', 'NotebookEdit'};

/// 對話裡讀寫檔案那一步的「预览」與寫出網頁那一步的「标注」（網頁端 ToolRow 的 onPreview、onAnnotate，路徑、紀錄那一行的 uuid
/// 與當時的工作目錄）：會話畫面包在對話外面；「标注」只在會話執行中給（沒有輸入卡就不能標注）。
class StepFiles extends InheritedWidget {
  const StepFiles({super.key, this.onPreview, this.onAnnotate, required super.child});

  final void Function(String path, String? uuid, String? cwd)? onPreview;
  final void Function(String path, String? uuid, String? cwd)? onAnnotate;

  static StepFiles? of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<StepFiles>();

  @override
  bool updateShouldNotify(StepFiles oldWidget) =>
      (oldWidget.onPreview == null) != (onPreview == null) || (oldWidget.onAnnotate == null) != (onAnnotate == null);
}

/// 有「预览」「标注」的那一列（`.step-line`）：步驟本身撐滿剩下的寬，後面是兩顆小按鈕（`.step-preview`：24×縮放高、左邊多 2、
/// 左右 7、圖示 13 接字隔 4，品牌色的字；滑鼠移上去是品牌色薄染的底）。都沒有時就是那一列本身。
class _StepLine extends StatelessWidget {
  const _StepLine({required this.row, this.preview, this.annotate});

  final Widget row;
  final ({String label, VoidCallback run})? preview;
  final ({String label, VoidCallback run})? annotate;

  @override
  Widget build(BuildContext context) {
    final preview = this.preview;
    final annotate = this.annotate;
    if (preview == null && annotate == null) return row;
    final touch = UiScale.touchOf(context);
    return _StepOverflowRow(
      overflowHit: touch,
      children: [
        Expanded(child: row),
        if (preview != null) _StepButton(icon: TapIcon.eye, text: '预览', label: preview.label, onTap: preview.run),
        if (annotate != null)
          _StepButton(icon: TapIcon.mousePointerClick, text: '标注', label: annotate.label, onTap: annotate.run),
      ],
    );
  }
}

/// 步驟清單的直向容器：觸控時先嚴格依各列自身排版範圍命中，避免相鄰列互搶點擊；
/// 無任何列承接時再向下外擴 5px 交給列右側「预览」「标注」的 [TouchHitPad]（維持 36px 觸控高度）。
class _StepListColumn extends Flex {
  const _StepListColumn({required this.overflowHit, super.spacing, super.children})
    : super(direction: Axis.vertical, mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch);

  final bool overflowHit;

  @override
  RenderFlex createRenderObject(BuildContext context) => _RenderStepListColumn(
    overflowHit: overflowHit,
    spacing: spacing,
    textDirection: getEffectiveTextDirection(context),
  );

  @override
  void updateRenderObject(BuildContext context, covariant _RenderStepListColumn renderObject) {
    super.updateRenderObject(context, renderObject);
    renderObject.overflowHit = overflowHit;
  }
}

class _RenderStepListColumn extends RenderFlex {
  _RenderStepListColumn({required this.overflowHit, super.spacing, super.textDirection})
    : super(direction: Axis.vertical, mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch);

  bool overflowHit;

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    if (!hasSize) return false;
    if (size.contains(position)) {
      RenderBox? child = lastChild;
      while (child != null) {
        final parentData = child.parentData! as FlexParentData;
        final local = position - parentData.offset;
        if (child.size.contains(local)) {
          final isHit = result.addWithPaintOffset(
            offset: parentData.offset,
            position: position,
            hitTest: (BoxHitTestResult res, Offset transformed) => child!.hitTest(res, position: transformed),
          );
          if (isHit) {
            result.add(BoxHitTestEntry(this, position));
            return true;
          }
        }
        child = parentData.previousSibling;
      }
    }
    if (overflowHit &&
        position.dx >= 0 &&
        position.dx <= size.width &&
        position.dy >= -5 &&
        position.dy <= size.height + 5) {
      if (defaultHitTestChildren(result, position: position)) {
        result.add(BoxHitTestEntry(this, position));
        return true;
      }
    }
    return false;
  }
}

/// 帶「预览」「标注」按鈕的單列容器：觸控時允許落在列上下 5px 內的點擊繼續傳遞給按鈕外層的 [TouchHitPad]。
class _StepOverflowRow extends Flex {
  const _StepOverflowRow({required this.overflowHit, super.children})
    : super(direction: Axis.horizontal, mainAxisSize: MainAxisSize.max);

  final bool overflowHit;

  @override
  RenderFlex createRenderObject(BuildContext context) =>
      _RenderStepOverflowRow(overflowHit: overflowHit, textDirection: getEffectiveTextDirection(context));

  @override
  void updateRenderObject(BuildContext context, covariant _RenderStepOverflowRow renderObject) {
    super.updateRenderObject(context, renderObject);
    renderObject.overflowHit = overflowHit;
  }
}

class _RenderStepOverflowRow extends RenderFlex {
  _RenderStepOverflowRow({required this.overflowHit, super.textDirection})
    : super(direction: Axis.horizontal, mainAxisSize: MainAxisSize.max);

  bool overflowHit;

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    if (!hasSize) return false;
    if (size.contains(position)) return super.hitTest(result, position: position);
    if (overflowHit &&
        position.dx >= 0 &&
        position.dx <= size.width &&
        position.dy >= -5 &&
        position.dy <= size.height + 5) {
      if (defaultHitTestChildren(result, position: position)) {
        result.add(BoxHitTestEntry(this, position));
        return true;
      }
    }
    return false;
  }
}

class _StepButton extends StatefulWidget {
  const _StepButton({required this.icon, required this.text, required this.label, required this.onTap});

  final TapIcon icon;
  final String text;
  final String label;
  final VoidCallback onTap;

  @override
  State<_StepButton> createState() => _StepButtonState();
}

class _StepButtonState extends State<_StepButton> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final k = cssPx(context);
    // 滑過的品牌色薄染只給滑鼠（`.step-preview:hover`）。
    final lit = _hover && !touch;
    // 觸控視覺高 26px 不撐高步驟列，由外層 TouchHitPad 維持 36px 命中熱區。
    return TouchHitPad(
      minWidth: touch ? 36 : 0,
      minHeight: touch ? 36 : 0,
      enabled: touch,
      child: Padding(
        padding: EdgeInsets.only(left: 2 * k),
        child: FocusTap(
          onTap: widget.onTap,
          radius: TapSizes.radiusXs * 6 / 5 * k,
          unit: k,
          child: Semantics(
            button: true,
            container: true,
            label: widget.label,
            excludeSemantics: true,
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              onEnter: (_) => setState(() => _hover = true),
              onExit: (_) => setState(() => _hover = false),
              child: NoSelectTap(
                behavior: HitTestBehavior.opaque,
                onTap: widget.onTap,
                child: AnimatedContainer(
                  duration: TapMotion.fast,
                  height: touch ? 26 : 24 * 13 / 14,
                  padding: EdgeInsets.symmetric(horizontal: 7 * k),
                  decoration: BoxDecoration(
                    color: lit ? c.brandSoft : null,
                    borderRadius: BorderRadius.circular(TapSizes.radiusXs * 6 / 5 * k),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 4 * k,
                    children: [
                      TapIconView(widget.icon, size: 13 * k, color: c.brand),
                      Text(
                        widget.text,
                        maxLines: 1,
                        softWrap: false,
                        style: TapText.sans(11.1429, height: 15.0429, weight: FontWeight.w500, color: c.brand),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 某些工具只提供摘要，展開該列時也要能讀完被省略的字。
String? _stepProse(ToolStep step) {
  bool long(String text) => text.length > 90 || text.contains('\n');
  final description = step.description;
  if (description != null && long(description)) return description;
  final summary = toolSummary(step);
  return toolDetail(step) == null && long(summary) ? summary : null;
}

/// 展開的工具步驟（`.step-detail`：電腦上對齊動詞、手機往左靠把寬度讓給改動與輸出，每一塊隔 6）：完整說明、命令或參數、
/// 這次的改動（DiffView）、結果；桌面端保留「预览文件」按鈕，行動端由步驟行尾端「预览」統一提供。
class _StepDetail extends StatelessWidget {
  const _StepDetail(this.step, {required this.tools, required this.onTool, this.onPreview, this.onFileAt});

  final ToolStep step;
  final Set<String> tools;
  final ValueChanged<String> onTool;

  /// 讀寫檔案的那一步：打開檔案預覽（桌面端保留；行動端為 null 避免與行尾「预览」重複）。
  final VoidCallback? onPreview;
  final void Function(String path, int? line, int? endLine)? onFileAt;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    // 已經在一塊淡底裡：命令與結果用頁面的底色加細邊，才看得出是另一塊。
    final code = codeTones(c, dark: TapTheme.of(context).dark, bg: c.bg);
    final detail = toolDetail(step);
    final result = step.result;
    final output = result?.text;
    final bash = step.name == 'Bash';
    final description = _stepProse(step);
    Widget command(String id, String text) {
      final style = TapText.mono(11.1429, height: 17.2714, color: bash ? code.codeFg : c.fg2);
      // `$ ` 不算進搜尋（符合處照命令本身數），選字引用時跟網頁端一樣連它一起。
      final lead = bash ? shellPrompt(code, code: true) : null;
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: bash ? code.codeBg : c.bg,
          borderRadius: BorderRadius.circular(TapSizes.radiusSm),
          border: Border.all(color: bash ? code.codeBorder : c.border),
        ),
        child: _StepText(
          id: id,
          text: text,
          style: style,
          lead: lead,
          spans: bash ? (shown) => shellSpans(shown, code, code: true) : null,
          toggleColor: bash ? code.hlKeyword : c.brand,
          fade: bash ? code.codeBg : c.bg,
          open: tools.contains(id),
          onToggle: () => onTool(id),
        ),
      );
    }

    final diff = result?.diff;
    final onPreview = this.onPreview;
    final k = cssPx(context);
    final markdownOutput = stepOutputIsMarkdown(step);
    final parts = [
      if (description != null)
        if (stepProseIsMarkdown(description))
          _ProcessText(
            description,
            block: '${step.key}:description',
            open: tools.contains('${step.key}:description'),
            onToggle: () => onTool('${step.key}:description'),
            lines: 6,
            characters: 1800,
            fade: sunkOf(c),
            onFileAt: onFileAt,
          )
        else
          _StepText(
            id: '${step.key}:description',
            text: description,
            code: false,
            style: TapText.sans(11.1429, height: 17.2714, color: c.fg2),
            toggleColor: c.brand,
            fade: sunkOf(c),
            searchText: false,
            open: tools.contains('${step.key}:description'),
            onToggle: () => onTool('${step.key}:description'),
          ),
      if (detail != null && detail.isNotEmpty) command('${step.key}:c', detail),
      // 每一行各自是一段可以搜尋的字（`.diff-text` 的 data-find），符合處照對話內搜尋標示。
      if (diff != null && diff.isNotEmpty)
        DiffView(
          hunks: diff,
          truncated: result?.truncated ?? false,
          text: (context, row, style, plain) => _findable(context, diffFindKey(step, row), row.code, style, plain),
        ),
      if (output != null && output.isNotEmpty)
        _StepOutput(
          id: '${step.key}:r',
          text: output,
          ok: result!.ok,
          markdown: markdownOutput,
          open: tools.contains('${step.key}:r'),
          onToggle: () => onTool('${step.key}:r'),
          onFileAt: onFileAt,
        ),
      // 「预览文件」（`.text-button.step-open`）：靠左、往左挪 8，圖示 14。桌面端保留；行動端省略避免與行尾「预览」重複。
      if (onPreview != null)
        Align(
          alignment: Alignment.centerLeft,
          child: Transform.translate(
            offset: Offset(-8 * k, 0),
            child: Semantics(
              container: true,
              child: TapTextButton(label: '预览文件', icon: TapIcon.eye, iconSize: 14 * k, onPressed: onPreview),
            ),
          ),
        ),
    ];
    return Padding(
      padding: EdgeInsets.fromLTRB(UiScale.mobileOf(context) ? 4 : 19 * k, 3 * k, 0, 6 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (index, part) in parts.indexed) ...[if (index > 0) SizedBox(height: 6 * k), part],
        ],
      ),
    );
  }
}

/// 工具的結果（`.code.is-output`，StepDetail 裡的 Clamp）：頁面的底（--bg）、框（--border）與字（--fg-2），等寬字、
/// 行高 1.55；失敗時（`.is-error`）框是 destructive 30% 混 border（oklch）、字是 destructive。超過 10 行（或 900 個字）
/// 先收成 10 行，下面一個「展开」；搜尋到裡面的字時整段顯示、不放「展开」。
class _StepOutput extends StatelessWidget {
  const _StepOutput({
    required this.id,
    required this.text,
    required this.ok,
    required this.open,
    required this.onToggle,
    this.markdown = false,
    this.onFileAt,
  });

  final String id;
  final String text;
  final bool ok;
  final bool open;
  final VoidCallback onToggle;
  final bool markdown;
  final void Function(String path, int? line, int? endLine)? onFileAt;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final style = TapText.mono(11.1429, height: 17.2714, color: ok ? c.fg2 : c.destructive);
    final find = ChatFindScope.of(context);
    final hit = markdown && (find?.hitsBlock((key: id, text: text, markdown: true)) ?? false);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: c.bg,
        borderRadius: BorderRadius.circular(TapSizes.radiusSm),
        border: Border.all(color: ok ? c.border : mix(c.destructive, 0.3, c.border)),
      ),
      child: markdown && ok
          ? FindBlockScope(
              block: id,
              child: MarkdownView(
                text,
                face: TapText.ui,
                fontSize: 11.1429,
                lineHeight: 1.55,
                color: c.fg2,
                onFileAt: onFileAt,
                codeBlockTools: true,
                excerpt: hit
                    ? null
                    : (
                        characters: 2400,
                        lines: 10,
                        open: open,
                        wrap: true,
                        fade: c.bg,
                        toggle: _ProcessToggle(open: open, onTap: onToggle, inline: !open),
                      ),
              ),
            )
          : _StepText(
              id: id,
              text: text,
              style: style,
              toggleColor: c.brand,
              fade: c.bg,
              open: open,
              onToggle: onToggle,
            ),
    );
  }
}

/// 命令、參數、結果不能按 Markdown 重排；依實際寬度排版行數折疊（至少超出 2 行才收），搜尋與複製仍照原文／實際選到的字。
class _StepText extends StatelessWidget {
  const _StepText({
    required this.id,
    required this.text,
    required this.style,
    required this.toggleColor,
    required this.open,
    required this.onToggle,
    this.fade,
    this.lead,
    this.spans,
    this.code = true,
    this.searchText = true,
  });

  final String id;
  final String text;
  final TextStyle style;
  final Color toggleColor;
  final Color? fade;
  final bool open;
  final VoidCallback onToggle;
  final TextSpan? lead;
  final List<InlineSpan> Function(String)? spans;
  final bool code;
  final bool searchText;

  @override
  Widget build(BuildContext context) {
    const lines = 10;
    final hit = _hit(context, text);
    return LayoutBuilder(
      builder: (context, box) {
        final measured = hit
            ? (overflow: false, cutoff: null)
            : _measureClamped(
                text: text,
                style: style,
                maxWidth: box.maxWidth,
                lines: lines,
                textDirection: Directionality.of(context),
                textScaler: MediaQuery.textScalerOf(context),
                lead: lead,
              );
        final long = measured.overflow;
        final clamped = long && !open && !hit;
        // 僅對超過 1000 字的超大輸出做收起前段裁切以避免排版負擔，一般十餘行文本由 maxLines 精確截斷。
        final shown = clamped && text.length > 1000 && measured.cutoff != null
            ? text.substring(0, measured.cutoff!)
            : text;
        final styled = spans?.call(shown);
        final plain = lead == null && styled == null
            ? Text(shown, maxLines: clamped ? lines : null, overflow: clamped ? TextOverflow.clip : null, style: style)
            : Text.rich(
                TextSpan(
                  children: [
                    ?lead,
                    ...?styled,
                    if (styled == null) TextSpan(text: shown),
                  ],
                ),
                maxLines: clamped ? lines : null,
                overflow: clamped ? TextOverflow.clip : null,
                style: style,
              );
        final content = hit && searchText ? FindText(text, block: id, style: style, spans: styled, lead: lead) : plain;
        final wrapped = code ? QuoteCode(text: '${lead?.text ?? ''}$shown', child: content) : content;
        final effectiveFade = _opaqueFade(fade);
        return _withExpandToggle(
          content: wrapped,
          overflow: long && !hit,
          open: open,
          fade: effectiveFade,
          toggle: _Toggle(
            open: open,
            color: toggleColor,
            onTap: onToggle,
            height: 17.2714,
            bottom: 1,
            inline: clamped && effectiveFade != null,
          ),
        );
      },
    );
  }
}

class _EarlierStepsRow extends StatefulWidget {
  const _EarlierStepsRow({required this.count, required this.onTap});

  final int count;
  final VoidCallback onTap;

  @override
  State<_EarlierStepsRow> createState() => _EarlierStepsRowState();
}

class _EarlierStepsRowState extends State<_EarlierStepsRow> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final label = '前面 ${widget.count} 步';
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm,
      child: Semantics(
        container: true,
        button: true,
        expanded: false,
        label: label,
        onTap: widget.onTap,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: NoSelectTap(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: Container(
              constraints: BoxConstraints(minHeight: touch ? 26 : 22 * 13 / 14),
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: _hover
                  ? BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm))
                  : null,
              child: Row(
                children: [
                  TapIconView(TapIcon.chevronsUpDown, size: 13, color: _hover ? c.fg2 : c.mutedFg),
                  const SizedBox(width: 6),
                  Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(
                      11.1429,
                      height: 15.0429,
                      weight: FontWeight.w500,
                      color: _hover ? c.fg : c.mutedFg,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 命令組（CommandGroup）：已完成是「运行了 N 条命令」、執行中是「正在执行 N 条命令」，附帶緊接的讀檔與搜尋統計；收起來時
/// 後面寫每一條在做什麼（CLI 寫的說明，放不下就省略；還在跑時寫最後一條），右邊是失敗幾條、轉圈與小箭頭（展開時轉向下）。
/// 展開後一條一列（左邊一條對準上方圖示中心的細線），展開時組標題不加底色，由正在執行的那一條步驟標底色。
/// 工作中最新的一組（[latest]）沒點過時展開，這一輪往下做了別的、做完了就收起；點過的照你點的（[kept]）。
class _CommandRun extends StatelessWidget {
  const _CommandRun({
    required this.entry,
    required this.live,
    required this.latest,
    required this.kept,
    required this.tools,
    required this.onTool,
    required this.onToggle,
    this.shownSteps,
    this.mark,
    this.onFileAt,
  });

  final _StepMark? mark;
  final void Function(String path, int? line, int? endLine)? onFileAt;
  final CommandGroup entry;

  /// 自動展開裁切列數時，僅顯示末尾這幾條命令；null 代表顯示整組 [entry.steps]。
  final List<ToolStep>? shownSteps;

  /// 這段步驟還在進行：還沒結果的命令轉圈。
  final bool live;

  /// 最新的一組（logic/steps.dart 的 latestCommands）。
  final bool latest;

  /// 點過的展開（true）或收起（false）；沒點過是 null。
  final bool? kept;
  final Set<String> tools;
  final ValueChanged<String> onTool;
  final ValueChanged<bool> onToggle;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final mobile = UiScale.mobileOf(context);
    // 搜尋中，裡面的命令或附帶讀檔有符合處就展開。
    final open = commandsOpen(
      kept: kept,
      latest: latest,
      hit: entry.steps.any((step) => stepBlocks(step, agent: false).any((block) => _hit(context, block.text))),
    );
    final dark = TapTheme.of(context).dark;
    final running = live && entry.steps.any((step) => step.result == null);
    final doneCount = entry.steps.where((step) => step.name == 'Bash' && step.result != null).length;
    final failed = entry.steps.where((step) => step.result != null && !step.result!.ok).length;
    final described = describedCommands(entry.steps);
    final extraStats = commandGroupExtraStats(entry.steps);
    final titleText = running ? '正在执行 ${entry.count} 条命令' : '运行了 ${entry.count} 条命令';
    final text = TapText.sans(11.1429, height: 15.0429, color: c.fg2);
    final last = entry.steps.last;
    // 右邊的圖示：收著時的轉圈照這一列的字色（--fg-2），將品牌色焦點留給展開後正在執行的單一步驟；小箭頭維持說明灰。
    final spin = c.fg2;
    final caret = c.mutedFg;
    // 展開時組標題不加底色（只留品牌色文字），避免與組內正在執行的步驟列雙層底色相疊。
    final rowBg = running && !open
        ? mix(c.brand, dark ? 0.12 : 0.06, const Color(0x00000000), space: MixSpace.oklab)
        : null;
    final nestBorder = running ? mix(c.brand, dark ? 0.36 : 0.28, c.border, space: MixSpace.oklab) : c.border;
    final hasCollapsedDesc = !open && (running || described.isNotEmpty);
    return _StepListColumn(
      overflowHit: touch,
      children: [
        FocusTap(
          onTap: () => onToggle(!open),
          radius: TapSizes.radiusSm,
          child: Semantics(
            container: true,
            button: true,
            expanded: open,
            child: NoSelectTap(
              behavior: HitTestBehavior.opaque,
              onTap: () => onToggle(!open),
              child: Container(
                constraints: BoxConstraints(minHeight: touch ? 26 : 22 * 13 / 14),
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                decoration: rowBg == null
                    ? null
                    : BoxDecoration(color: rowBg, borderRadius: BorderRadius.circular(TapSizes.radiusSm)),
                child: Row(
                  children: [
                    TapIconView(TapIcon.squareTerminal, size: 13, color: running ? c.brand : c.mutedFg),
                    const SizedBox(width: 6),
                    Text(
                      titleText,
                      style: text.copyWith(
                        fontWeight: running ? FontWeight.w600 : FontWeight.w500,
                        color: running ? c.brand : null,
                      ),
                    ),
                    if (extraStats.isNotEmpty) ...[
                      const SizedBox(width: 6),
                      Text(extraStats, style: TapText.sans(10.6786, height: 14.4161, color: c.mutedFg)),
                      if (hasCollapsedDesc) ...[
                        const SizedBox(width: 5),
                        Text('·', style: TapText.sans(10.6786, height: 14.4161, color: c.mutedFg)),
                      ],
                    ],
                    // 還在跑、收著時寫最後一條在做什麼：CLI 寫的說明，沒有就寫命令（照語法上色）。
                    if (running && !open) ...[
                      SizedBox(width: extraStats.isNotEmpty ? 5 : 6),
                      Expanded(
                        child: Text.rich(
                          TextSpan(
                            children: switch (last.description) {
                              final description? => [TextSpan(text: description)],
                              null =>
                                last.name == 'Bash' ? shellSpans(last.summary, c) : [TextSpan(text: last.summary)],
                            },
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.mono(10.2143, height: 13.7893, color: c.mutedFg),
                        ),
                      ),
                    ]
                    // 收著時寫每一條在做什麼（`.step-desc.is-list`，CLI 自己寫的說明，跟終端一樣），放不下就省略。
                    else if (!open && described.isNotEmpty) ...[
                      SizedBox(width: extraStats.isNotEmpty ? 5 : 6),
                      Expanded(
                        child: Text(
                          described.join('、'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(10.6786, height: 14.4161, color: c.mutedFg),
                        ),
                      ),
                    ] else
                      const Spacer(),
                    // 右邊（`.step-meta`）：跟前面隔 6，裡面隔 5。
                    const SizedBox(width: 6),
                    if (failed > 0) ...[
                      Text('$failed 条失败', style: TapText.sans(10.2143, height: 13.7893, color: c.destructive)),
                      const SizedBox(width: 5),
                    ],
                    if (running) ...[
                      if (entry.count > 1) ...[
                        Semantics(
                          label: '执行中',
                          child: ExcludeSemantics(
                            child: Text(
                              '$doneCount/${entry.count}',
                              style: TapText.sans(
                                10.2143,
                                height: 13.7893,
                                weight: FontWeight.w600,
                                color: c.brand,
                              ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                            ),
                          ),
                        ),
                        const SizedBox(width: 5),
                      ],
                      // 展開時底下正在執行的那一條自己會轉圈，這一列只寫進度，不重複轉。
                      if (!open) ...[ExcludeSemantics(child: Spinner(size: 14, color: spin)), const SizedBox(width: 5)],
                    ],
                    AnimatedRotation(
                      turns: open ? 0.25 : 0,
                      duration: TapMotion.fast,
                      curve: tapEase,
                      child: TapIconView(TapIcon.chevronRight, size: 12, stroke: 2, color: caret),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        if (open)
          Container(
            margin: mobile ? const EdgeInsets.fromLTRB(12, 2, 0, 3) : const EdgeInsets.fromLTRB(12, 1, 0, 3),
            padding: mobile ? const EdgeInsets.fromLTRB(3, 1, 0, 1) : const EdgeInsets.fromLTRB(7, 1, 0, 1),
            decoration: BoxDecoration(
              border: Border(left: BorderSide(color: nestBorder)),
            ),
            child: _StepListColumn(
              overflowHit: touch,
              children: [
                for (final step in shownSteps ?? entry.steps)
                  _ToolRow(step: step, live: live, tools: tools, onTool: onTool, mark: mark, onFileAt: onFileAt),
              ],
            ),
          ),
      ],
    );
  }
}

/// 步驟清單裡的一列思考（ThinkingRow）：平常固定佔一行（腦袋圖示直接接標題或第一句，不寫「思考」二字，讀屏標籤保留「思考」），
/// 點擊展開不限行數的緊湊全文。
class _ThinkingRow extends StatelessWidget {
  const _ThinkingRow(this.step, {required this.expanded, required this.onToggle, this.onFileAt});

  final ThinkingStep step;
  final bool expanded;
  final VoidCallback onToggle;
  final void Function(String path, int? line, int? endLine)? onFileAt;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final ms = step.ms;
    final parts = splitThoughtHeaderAndBody(step);
    final summary = parts.summary;
    final body = parts.body;
    final find = ChatFindScope.of(context);
    final bodyHit = body.isNotEmpty && (find?.hitsBlock((key: step.key, text: body, markdown: true)) ?? false);
    final expandable = body.isNotEmpty;
    final show = (expanded || bodyHit) && expandable;
    final canToggle = expandable && !bodyHit;
    final titleStyle = TapText.sans(11.1429, height: 15.0429, weight: FontWeight.w500, color: c.fg2);
    final semanticsLabel = [
      summary.isEmpty ? '思考' : '思考：$summary',
      if (ms != null && ms >= 1000) duration(ms),
    ].join('，');
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: 6, vertical: touch ? 0 : 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          FocusTap(
            onTap: canToggle ? onToggle : null,
            radius: TapSizes.radiusXs * 6 / 5,
            child: Semantics(
              container: true,
              button: expandable,
              expanded: expandable ? show : null,
              label: semanticsLabel,
              onTap: canToggle ? onToggle : null,
              excludeSemantics: true,
              child: NoSelectTap(
                behavior: HitTestBehavior.opaque,
                onTap: canToggle ? onToggle : null,
                child: Container(
                  constraints: BoxConstraints(minHeight: touch ? 26 : 22 * 13 / 14),
                  padding: touch ? const EdgeInsets.symmetric(vertical: 2) : EdgeInsets.zero,
                  child: Row(
                    children: [
                      TapIconView(TapIcon.brain, size: 13, color: c.mutedFg),
                      const SizedBox(width: 6),
                      Expanded(
                        child: summary.isEmpty
                            ? const SizedBox.shrink()
                            : parts.headerStripped
                            ? _findable(
                                context,
                                '${step.key}:t',
                                summary,
                                titleStyle,
                                Text(summary, maxLines: 1, overflow: TextOverflow.ellipsis, style: titleStyle),
                              )
                            : Text(summary, maxLines: 1, overflow: TextOverflow.ellipsis, style: titleStyle),
                      ),
                      if (ms != null && ms > 0) ...[
                        const SizedBox(width: 6),
                        Text(duration(ms), style: TapText.sans(10.6786, color: c.mutedFg)),
                      ],
                      if (expandable) ...[
                        const SizedBox(width: 5),
                        AnimatedRotation(
                          turns: show ? 0.25 : 0,
                          duration: TapMotion.fast,
                          curve: tapEase,
                          child: TapIconView(TapIcon.chevronRight, size: 12, stroke: 2, color: c.mutedFg),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (show)
            _ProcessText(
              body,
              block: step.key,
              open: true,
              onToggle: onToggle,
              unlimited: true,
              compact: true,
              fade: sunkOf(c),
              onFileAt: onFileAt,
            ),
        ],
      ),
    );
  }
}

/// 計劃（`.chat-plan`）：「计划」與確認的狀態，下面是計劃的內容。
class _Plan extends StatelessWidget {
  const _Plan({required this.item, required this.tables, this.image, this.reply, this.onFileAt});

  final PlanItem item;
  final MarkdownTableMemory tables;
  final MarkdownImageBuilder? image;
  final Widget Function(String text, MarkdownImageBuilder? image)? reply;
  final void Function(String path, int? line, int? endLine)? onFileAt;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final result = item.result;
    final state = result == null ? '等你确认' : (result.ok ? '已确认' : '未采用');
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(TapSizes.radiusLg),
        border: Border.all(color: c.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              TapIconView(TapIcon.clipboardList, size: 15, color: c.fg2),
              const SizedBox(width: 6),
              Text(
                '计划',
                style: TapText.sans(12.5357, height: 20.0571, weight: FontWeight.w600, color: c.fg),
              ),
              const SizedBox(width: 8),
              Text(
                state,
                style: TapText.sans(
                  10.6786,
                  color: result == null
                      ? c.warning
                      : result.ok
                      ? c.success
                      : c.mutedFg,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          _Reply(
            tables: tables,
            block: item.key,
            streaming: false,
            text: item.text,
            image: image,
            reply: reply,
            onFileAt: onFileAt,
          ),
        ],
      ),
    );
  }
}

/// 一輪的收尾列（web/src/Conversation.tsx 的 TurnFooter）：一行小字寫這一輪改了什麼、測試結論、花費、用時與完成的時刻，
/// 右邊是複製、复制为图片、回到提问、交付與更多。電腦上滑過這一輪的任一處、或鍵盤停在上面時才顯示右邊的按鈕，手機一直顯示。
/// 「更多」從按鈕下方拉出選單（回到提问只在手機上，分叉只在最新一則回覆，回到這一輪之前照 CLI 能不能做）；點花費與用時打開
/// 這一輪的用量小框（turn_stats.dart）。
class _TurnFooter extends StatefulWidget {
  const _TurnFooter({
    required this.item,
    required this.recapOpen,
    required this.onRecapToggle,
    required this.outcome,
    required this.onMissing,
    required this.hovered,
    this.share,
    this.onResult,
    this.onChanges,
    this.onPrompt,
    this.onFileAt,
    this.cut = false,
    this.findPrompt,
    this.onFork,
    this.onRewind,
    this.rewindHint,
    this.rewindMenu,
  });

  /// 打開這一輪的交付卡、看這一輪的改動（右側欄）。
  final ValueChanged<String>? onResult;
  final ValueChanged<String>? onChanges;

  /// 回到這一輪的提問（捲過去、閃一下）。
  final ValueChanged<String>? onPrompt;
  final void Function(String path, int? line, int? endLine)? onFileAt;

  /// 這一輪的提問還沒讀進來（對話只讀了最後一段，這一輪又很長，網頁端的 cut）：「回到这一轮的提问」「回到这一轮之前」照樣
  /// 有，按了先往前讀到那一輪（[findPrompt]）。
  final bool cut;

  /// 往前讀到這一輪的提問，傳回它的 key；讀不到傳回 null。
  final Future<String?> Function(String key)? findPrompt;

  /// 「从这里分叉」：只在最新一則回覆（CLI 只能從目前為止整段分叉）；不能分叉時是 null。
  final Future<void> Function()? onFork;

  /// 「回到这一轮之前」（給那一輪提問的 key）；CLI 不能回退時是 null。[rewindHint] 是右邊的小字（打開清單的命令）。
  final ValueChanged<String>? onRewind;
  final String? rewindHint;

  /// 包住「⋯」：回到這一輪之前時，CLI 的動作選單從它旁邊彈出（rewind_menu.dart）。
  final Widget Function(Widget button)? rewindMenu;

  final TurnItem item;
  final bool recapOpen;
  final VoidCallback onRecapToggle;

  /// 「复制为图片」；沒有時按鈕照舊提示還沒有。
  final TurnShare? share;

  /// 這一輪的成果：改了幾個檔案、測試的結論。
  final RoundOutcome? outcome;

  /// 滑鼠停在哪一輪（收尾列的 key）：是這一輪時顯示右邊的按鈕。
  final ValueListenable<String?> hovered;
  final ValueChanged<String> onMissing;

  @override
  State<_TurnFooter> createState() => _TurnFooterState();
}

class _TurnFooterState extends State<_TurnFooter> {
  var _copied = false;

  /// 「复制为图片」的小框開著沒有；複製的結果（按鈕打勾或寫沒能生成，1.8 秒後換回來）。
  var _menu = false;
  ShareResult? _imaging;
  Timer? _imagingTimer;

  /// 「更多」的選單開著（那顆按鈕照打開的樣子畫，`.turn-more.is-on`）；用量小框開著（`.turn-stats.is-on`）。
  var _more = false;
  var _stats = false;
  final _moreKey = GlobalKey(debugLabel: 'turn-more');

  @override
  void dispose() {
    _imagingTimer?.cancel();
    super.dispose();
  }

  void _imaged(ShareResult result) {
    if (!mounted) return;
    _imagingTimer?.cancel();
    setState(() => _imaging = result);
    _imagingTimer = Timer(const Duration(milliseconds: 1800), () {
      if (mounted) setState(() => _imaging = null);
    });
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.item.text ?? ''));
    if (!mounted) return;
    setState(() => _copied = true);
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    if (mounted) setState(() => _copied = false);
  }

  /// 有提問（讀進來了，或在前面還沒讀）才有「回到提问」「回到这一轮之前」。
  bool get _asked => widget.item.prompt != null || (widget.cut && widget.findPrompt != null);

  /// 這一輪的提問：還沒讀進來時先往前讀。
  Future<String?> _locate() async => widget.item.prompt ?? await widget.findPrompt?.call(widget.item.key);

  /// 回到這一輪的提問（還沒讀進來時讀到了才捲過去）。
  Future<void> _toPrompt() async {
    final target = await _locate();
    if (target != null && mounted) widget.onPrompt?.call(target);
  }

  /// 編輯工具改到的檔案；沒有（或提問還沒讀進來，算不完整）時是 0。
  int get _files => widget.item.prompt == null ? 0 : widget.outcome?.files ?? 0;

  /// 這一輪改了幾行：編輯工具的加總；沒有用編輯工具時照後端算的（例如用命令改的）。
  ({int added, int removed}) get _lines => _files > 0
      ? (added: widget.outcome!.added, removed: widget.outcome!.removed)
      : (added: widget.item.added ?? 0, removed: widget.item.removed ?? 0);

  /// 看得到這一輪的 diff：有改動、有提問（照提問找這一輪）。
  bool get _changed =>
      widget.item.prompt != null &&
      (_files > 0 || (widget.onChanges != null && (_lines.added != 0 || _lines.removed != 0)));

  void _changes() => widget.onChanges != null ? widget.onChanges!(widget.item.prompt!) : widget.onMissing('改动');

  /// 「更多」裡的項目（網頁端的 actions）：手機上還有回到提问（後面一條分隔線）；从这里分叉只在最新一則回覆，
  /// 開好新的會話才收起；回到这一轮之前照 CLI 能不能做，提問還沒讀進來時先往前讀。
  List<MenuEntry> _actions(bool touch) {
    final asked = _asked;
    final fork = widget.onFork;
    final rewind = widget.onRewind;
    return [
      if (touch && asked) MenuEntry(id: 'prompt', label: '回到提问', icon: TapIcon.arrowUpToLine, run: _toPrompt),
      if (fork != null)
        MenuEntry(
          id: 'fork',
          label: '从这里分叉',
          icon: TapIcon.gitFork,
          hint: '另开会话',
          separated: touch && asked,
          run: fork,
        ),
      if (asked && rewind != null)
        MenuEntry(
          id: 'rewind',
          label: '回到这一轮之前',
          icon: TapIcon.undo2,
          hint: widget.rewindHint,
          separated: touch && fork == null,
          run: () async {
            final target = await _locate();
            if (target != null && mounted) rewind(target);
          },
        ),
    ];
  }

  /// 「更多」那顆按鈕的名稱：列出裡面有哪些（網頁端的 aria-label）。
  String _moreLabel(List<MenuEntry> actions) =>
      '更多操作：${actions.map((action) => action.label.replaceAll('…', '')).join('、')}';

  /// 從「⋯」下方拉出選單（貼著按鈕的左緣、下面 4；下面放不下時往上翻，底邊在按鈕上面 4）。
  void _openMore(bool touch) {
    final anchor = _moreKey.currentContext;
    if (anchor == null || _more) return;
    final rect = overlayRect(anchor);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    setState(() => _more = true);
    showContextMenu(
      context,
      x: rect.left,
      y: rect.bottom + 4 * px,
      flipY: rect.top - 4 * px,
      dropdown: true,
      items: _actions(touch),
      onClose: () {
        if (mounted) setState(() => _more = false);
      },
    );
  }

  /// 「⋯」（[button] 照名稱與點了做什麼畫出那顆按鈕）：回到這一輪之前時 CLI 的動作選單從它旁邊彈出。沒有項目時沒有這顆。
  Widget? _moreButton(bool touch, Widget Function(String label, VoidCallback onTap) button) {
    final actions = _actions(touch);
    if (actions.isEmpty) return null;
    final shown = KeyedSubtree(key: _moreKey, child: button(_moreLabel(actions), () => _openMore(touch)));
    return widget.rewindMenu?.call(shown) ?? shown;
  }

  /// 用量（[button] 照點了做什麼畫出那顆按鈕）：點了打開這一輪的用量小框，再點一次收起。
  Widget _statsButton(Widget Function(VoidCallback onTap) button) => TurnStatsMenu(
    open: _stats,
    item: widget.item,
    onClose: () {
      if (mounted) setState(() => _stats = false);
    },
    child: button(() => setState(() => _stats = !_stats)),
  );

  /// 用量那顆按鈕的名稱。
  String get _statsLabel {
    final item = widget.item;
    final cost = item.cost;
    final at = item.at;
    final parts = [
      if (item.ms > 0) '用时 ${duration(item.ms)}',
      if (cost != null && cost > 0) '花费 ${formatUsd(cost)}',
      if (item.ms <= 0 && (cost == null || cost <= 0) && at != null)
        format.clock(at, clock.now().millisecondsSinceEpoch),
    ];
    return '这一轮的用量：${parts.join('，')}，查看 token 与缓存';
  }

  String get _imageLabel => switch (_imaging) {
    ShareResult.copied => '已复制为图片',
    ShareResult.saved => '已保存图片',
    ShareResult.failed => '没能生成图片',
    null => '把这一轮复制为图片…',
  };

  /// 复制为图片做好了（按鈕打勾）。
  bool get _imageDone => _imaging == ShareResult.copied || _imaging == ShareResult.saved;

  /// 「复制为图片」：點了旁邊冒出設定與預覽的小框（[button] 照點了做什麼畫出那顆按鈕）。沒有給 [TurnShare] 時（測試、
  /// 子代理的過程，那裡沒有收尾列）照舊提示。頁首那一輪的提問還沒讀進來時先往前讀，選好按「复制图片」時多半已經好了。
  Widget _image(Widget Function(VoidCallback onTap) button) {
    final share = widget.share;
    if (share == null) return button(() => widget.onMissing('复制为图片'));
    return ShareImageMenu(
      open: _menu,
      share: share,
      turn: widget.item.key,
      onDone: _imaged,
      onClose: () {
        if (mounted) setState(() => _menu = false);
      },
      child: button(() {
        if (!_menu && widget.item.prompt == null && widget.cut) unawaited(widget.findPrompt?.call(widget.item.key));
        setState(() => _menu = !_menu);
      }),
    );
  }

  void _result() => widget.onResult != null ? widget.onResult!(widget.item.prompt!) : widget.onMissing('交付卡');

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final c = TapTheme.colorsOf(context);
    // 手機（觸控或窄螢幕，網頁端的 TOUCH_FOOTER）與滑鼠的按鈕大小不同，手機上沒有滑過，一直顯示。
    final touch = UiScale.mobileOf(context) || UiScale.touchOf(context);
    final k = cssPx(context);
    final meta = _metaPart(context);
    final outcome = item.prompt == null ? null : widget.outcome;
    final files = _files;
    final lines = _lines;
    final tests = outcome?.tests ?? TestStatus.none;
    final nowMs = clock.now().millisecondsSinceEpoch;
    final usage = [
      if (item.cost case final cost? when cost > 0) formatUsd(cost),
      if (item.ms > 0) duration(item.ms),
      if (item.at case final at?) format.clock(at, nowMs),
    ];
    final hasFiles = files > 0 || (_changed && (lines.added != 0 || lines.removed != 0));
    final hasLines = lines.added != 0 || lines.removed != 0;
    final testsText = tests != TestStatus.none || files > 0 ? outcomeTests(outcome!) : null;
    final usageTexts = [for (final part in usage) PartText.text(meta, part)];

    Widget buildFooterRow(_TouchFooterDensity density) {
      TextStyle small(Color color) => PartText.style(meta, codaText(context, color: color, size: density.fontSize));
      // 不能點的文字也佔滿一行的高度：折成幾行時，只有文字的那一行才不會貼著上面的回覆。
      Widget plain(Widget child) => Container(
        constraints: BoxConstraints(minHeight: UiScale.touchOf(context) ? 42 : 24 * k),
        padding: EdgeInsets.symmetric(horizontal: density.pad * k),
        child: Align(widthFactor: 1, heightFactor: 1, child: child),
      );
      final row = TrailingWrap(
        // 每一段左右各帶 pad 的內距（可以點的滑過時是淡灰底的邊），整行往外伸出同樣的 pad，折成幾行時每一行的字都貼齊正文的左緣。
        spacing: density.spacing * k,
        children: [
          if (hasFiles)
            plain(
              Text.rich(
                TextSpan(
                  children: [
                    if (files > 0) TextSpan(text: '改了 $files 个文件'),
                    // 沒有行數可寫的（例如 CLI 沒給差異）不寫 +0 −0：那不是「沒有改動」。
                    if (hasLines) ...[
                      if (files > 0) const TextSpan(text: '\u3000'),
                      TextSpan(
                        text: '+${lines.added}',
                        style: TextStyle(color: c.success),
                      ),
                      const TextSpan(text: ' '),
                      TextSpan(
                        text: '−${lines.removed}',
                        style: TextStyle(color: c.destructive),
                      ),
                    ],
                  ],
                ),
                style: small(c.mutedFg),
              ),
            ),
          // 測試沒過、還沒跑完：點了看交付卡裡的結果。沒跑測試只在改了檔案時寫，問答的一輪不必提醒。
          if (tests != TestStatus.none)
            CodaLink(
              label: '${testsText!}，查看结果',
              tip: '查看测试结果',
              color: tests == TestStatus.fail ? c.destructive : null,
              horizontalPadding: density.pad,
              onTap: _result,
              builder: (context, color) => Text(testsText, style: small(color)),
            )
          else if (files > 0)
            plain(Text(testsText!, style: small(c.mutedFg))),
          if (usageTexts.isNotEmpty)
            _statsButton(
              (onTap) => CodaLink(
                label: _statsLabel,
                tip: '查看 token 与缓存',
                color: _stats ? null : c.mutedFg,
                on: _stats,
                horizontalPadding: density.pad,
                onTap: onTap,
                builder: (context, color) => Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: density.usageGap * k,
                  children: [for (final part in usageTexts) Text(part, style: small(color))],
                ),
              ),
            ),
          if (_changed)
            CodaLink(
              label: '这一轮新增 ${lines.added} 行、删除 ${lines.removed} 行，查看改动',
              horizontalPadding: density.pad,
              onTap: _changes,
              builder: (context, color) => Text('查看改动', style: small(color)),
            ),
          ValueListenableBuilder(
            valueListenable: widget.hovered,
            builder: (context, hovered, child) => HoverReveal(
              shown: touch || hovered == item.key || _menu || _more || _stats || _copied || _imaging != null,
              child: child!,
            ),
            child: Row(mainAxisSize: MainAxisSize.min, children: _buttons(touch, density)),
          ),
        ],
      );
      // 右邊伸出的是按鈕圖示外面的留白：最後一顆的圖示貼齊正文的右緣。
      return Outset(left: density.pad * k, right: touch ? density.rightOutset : 6 * k, child: row);
    }

    final recap = item.recap;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (touch)
          LayoutBuilder(
            builder: (context, constraints) => buildFooterRow(
              _pickTouchDensity(
                context: context,
                baseWidth: constraints.maxWidth,
                k: k,
                meta: meta,
                mutedFg: c.mutedFg,
                files: files,
                lines: lines,
                hasFiles: hasFiles,
                hasLines: hasLines,
                testsText: testsText,
                usageTexts: usageTexts,
              ),
            ),
          )
        else
          buildFooterRow(_TouchFooterDensity.regular),
        if (recap != null) ...[
          SizedBox(height: 6 * k),
          _Recap(
            recap.text,
            block: '${item.key}:recap',
            open: widget.recapOpen,
            onToggle: widget.onRecapToggle,
            onFileAt: widget.onFileAt,
          ),
        ],
      ],
    );
  }

  /// 手機端當跨日時間戳、高額花費與長耗時並存時，預設間距可能將右側四顆操作鈕單獨擠到下一行；此時按需收緊間距與按鈕寬度，
  /// 讓最後一行文字（「$17.08 … 查看改动」）與右側操作鈕保持同行，僅在極窄螢幕或大字級確實放不下時維持原折行。
  _TouchFooterDensity _pickTouchDensity({
    required BuildContext context,
    required double baseWidth,
    required double k,
    required PartStyle meta,
    required Color mutedFg,
    required int files,
    required ({int added, int removed}) lines,
    required bool hasFiles,
    required bool hasLines,
    required String? testsText,
    required List<String> usageTexts,
  }) {
    if (!baseWidth.isFinite) return _TouchFooterDensity.regular;
    final item = widget.item;
    final text = item.text;
    final buttonCount =
        (text != null && text.isNotEmpty ? 1 : 0) +
        1 +
        (item.prompt != null ? 1 : 0) +
        (_actions(true).isNotEmpty ? 1 : 0);
    if (buttonCount == 0) return _TouchFooterDensity.regular;

    final baseStyle = DefaultTextStyle.of(context).style;
    final scaler = MediaQuery.textScalerOf(context);
    final dir = Directionality.of(context);
    final locale = Localizations.maybeLocaleOf(context);
    final filesSample = hasFiles
        ? [
            if (files > 0) '改了 $files 个文件',
            if (hasLines) ...[if (files > 0) '\u3000', '+${lines.added} −${lines.removed}'],
          ].join()
        : null;

    ({int rows, bool sharesLastTextRow}) evaluate(_TouchFooterDensity d, {required double slack}) {
      final style = baseStyle.merge(PartText.style(meta, codaText(context, color: mutedFg, size: d.fontSize)));
      double measure(String s) {
        final painter = TextPainter(
          text: TextSpan(text: s, style: style),
          textDirection: dir,
          textScaler: scaler,
          locale: locale,
        )..layout();
        final width = painter.width;
        painter.dispose();
        return width;
      }

      final padPx = d.pad * k;
      final segments = <double>[
        if (filesSample != null) measure(filesSample) + 2 * padPx,
        if (testsText != null) measure(testsText) + 2 * padPx,
        if (usageTexts.isNotEmpty)
          usageTexts.fold<double>(0, (sum, part) => sum + measure(part)) +
              math.max(0, usageTexts.length - 1) * d.usageGap * k +
              2 * padPx,
        if (_changed) measure('查看改动') + 2 * padPx,
      ];
      if (segments.isEmpty) return (rows: 1, sharesLastTextRow: true);

      final wrapWidth = baseWidth + padPx + d.rightOutset;
      final sp = d.spacing * k;
      var rows = 1;
      var x = 0.0;
      var onRow = 0;
      for (final w in segments) {
        if (onRow > 0 && x + sp + w > wrapWidth + 0.01) {
          rows++;
          x = 0;
          onRow = 0;
        }
        final left = onRow == 0 ? 0.0 : x + sp;
        x = left + w;
        onRow++;
      }
      final buttonsWidth = buttonCount * d.buttonWidth;
      final shares = x + sp + buttonsWidth <= wrapWidth + 0.01 - slack;
      if (!shares) rows++;
      return (rows: rows, sharesLastTextRow: shares);
    }

    final regular = evaluate(_TouchFooterDensity.regular, slack: 0);
    if (regular.sharesLastTextRow) return _TouchFooterDensity.regular;
    for (final candidate in const [_TouchFooterDensity.compact, _TouchFooterDensity.tight]) {
      final result = evaluate(candidate, slack: 1);
      if (result.sharesLastTextRow && result.rows < regular.rows) return candidate;
    }
    return _TouchFooterDensity.regular;
  }

  /// 右邊的按鈕：複製、复制为图片、回到提问（手機在「更多」裡）、交付、更多。手機上長按複製可打開「分段复制」。
  List<Widget> _buttons(bool touch, _TouchFooterDensity density) {
    final item = widget.item;
    final text = item.text;
    Widget button(
      TapIcon icon,
      String label,
      VoidCallback onTap, {
      bool on = false,
      bool done = false,
      String? hint,
      VoidCallback? onLongPress,
    }) => touch
        ? _TurnAction(
            icon: icon,
            stroke: done ? 2 : 1.75,
            label: label,
            hint: hint,
            on: on,
            width: density.buttonWidth,
            iconSize: density.iconSize,
            onTap: onTap,
            onLongPress: onLongPress,
          )
        : _DeskAction(icon: icon, stroke: done ? 2 : 1.75, label: label, on: on, onTap: onTap);
    return [
      if (text != null && text.isNotEmpty)
        button(
          _copied ? TapIcon.check : TapIcon.copy,
          _copied ? '已复制回复' : '复制这一轮的回复',
          _copy,
          done: _copied,
          hint: touch && !_copied ? '长按分段复制' : null,
          onLongPress: () => showChatCopySheet(context, markdown: text),
        ),
      // 复制为图片：每一輪都有（沒有提問的一輪從上一個收尾列之後畫起）。
      _image(
        (onTap) =>
            button(_imageDone ? TapIcon.check : TapIcon.imageDown, _imageLabel, onTap, on: _menu, done: _imageDone),
      ),
      if (!touch && _asked) button(TapIcon.arrowUpToLine, '回到这一轮的提问', _toPrompt),
      // 交付：這一輪的證據與驗收（測試結論、你決定的通過或還需修改）；有提問的一輪才有。
      if (item.prompt != null)
        button(TapIcon.clipboardCheck, '这一轮的交付卡：测试${testLabel[widget.outcome?.tests ?? TestStatus.none]}', _result),
      ?_moreButton(touch, (label, onTap) => button(TapIcon.ellipsis, label, onTap, on: _more)),
    ];
  }
}

/// 主題給回覆底下那一列的時刻、用時、改動與交付（`.turn-meta`）寫的樣子。
PartStyle _metaPart(BuildContext context) => PartScope.resolve(context, [const PartNode('turn-meta')]);

/// 主題給時間（步驟的用時、工作中的計時，`.steps-time`、`.live-time`）寫的樣子。
PartStyle _timePart(BuildContext context) => PartScope.resolve(context, [const PartNode('time')]);

/// 主題給小標籤（工作區塊裡的模型名稱 `.work-model`、對話刻度旁清單的說明…）寫的樣子。
PartStyle _labelPart(BuildContext context) => PartScope.resolve(context, [const PartNode('label')]);

/// 收尾列的按鈕（滑鼠的排法，`.turn-action`）：26 見方、圖示 14；滑過、或打開的小框對著它時淡灰底、圖示變深。
class _DeskAction extends StatefulWidget {
  const _DeskAction({required this.icon, required this.label, required this.onTap, this.stroke, this.on = false});

  final TapIcon icon;
  final String label;
  final VoidCallback onTap;
  final double? stroke;
  final bool on;

  @override
  State<_DeskAction> createState() => _DeskActionState();
}

class _DeskActionState extends State<_DeskAction> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    const px = desktopPx;
    final lit = _hover || widget.on;
    return TitleTip(
      message: widget.label,
      child: FocusTap(
        onTap: widget.onTap,
        radius: TapSizes.radiusSm * 7 / 8 * px,
        unit: px,
        child: Semantics(
          button: true,
          label: widget.label,
          excludeSemantics: true,
          child: MouseRegion(
            onEnter: (_) => setState(() => _hover = true),
            onExit: (_) => setState(() => _hover = false),
            child: NoSelectTap(
              behavior: HitTestBehavior.opaque,
              onTap: widget.onTap,
              child: Container(
                width: 26 * px,
                height: 26 * px,
                alignment: Alignment.center,
                decoration: lit
                    ? BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * px))
                    : null,
                child: TapIconView(widget.icon, size: 14 * px, stroke: widget.stroke, color: lit ? c.fg : c.mutedFg),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 手機收尾列的橫向密度檔位：預設維持寬鬆排版，當長時間戳／高額花費與「查看改动」將右側操作鈕擠到獨立新行時按需收緊。
class _TouchFooterDensity {
  const _TouchFooterDensity({
    required this.fontSize,
    required this.pad,
    required this.spacing,
    required this.usageGap,
    required this.buttonWidth,
    required this.iconSize,
    required this.rightOutset,
  });

  final double fontSize;
  final double pad;
  final double spacing;
  final double usageGap;
  final double buttonWidth;
  final double iconSize;
  final double rightOutset;

  static const regular = _TouchFooterDensity(
    fontSize: 12.5,
    pad: 6,
    spacing: 2,
    usageGap: 10,
    buttonWidth: 36,
    iconSize: 16.5,
    rightOutset: 10,
  );

  static const compact = _TouchFooterDensity(
    fontSize: 11.5,
    pad: 4,
    spacing: 1,
    usageGap: 5,
    buttonWidth: 28,
    iconSize: 15.5,
    rightOutset: 6.25,
  );

  static const tight = _TouchFooterDensity(
    fontSize: 11,
    pad: 3.5,
    spacing: 1,
    usageGap: 4,
    buttonWidth: 25,
    iconSize: 15,
    rightOutset: 5,
  );
}

/// 收尾列的按鈕（`.turn-action`，預設視覺 36×36、緊湊時收窄寬度，佔 42 高、整塊點得到）；[on] 時淡灰底、字變深。
class _TurnAction extends StatelessWidget {
  const _TurnAction({
    required this.icon,
    required this.label,
    required this.onTap,
    this.hint,
    this.onLongPress,
    this.stroke,
    this.on = false,
    this.width = 36,
    this.iconSize = 16.5,
  });

  final TapIcon icon;
  final String label;
  final String? hint;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final double? stroke;
  final bool on;
  final double width;
  final double iconSize;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final inner = Container(
      width: width,
      height: 36,
      alignment: Alignment.center,
      decoration: on
          ? BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8))
          : null,
      child: TapIconView(icon, size: iconSize, stroke: stroke, color: on ? c.fg : c.mutedFg),
    );
    return TouchHitPad(
      minWidth: width >= 36 ? 40 : width,
      minHeight: 42,
      child: FocusTap(
        onTap: onTap,
        radius: TapSizes.radiusSm * 7 / 8,
        child: Semantics(
          button: true,
          label: label,
          hint: hint,
          excludeSemantics: true,
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onLongPress: onLongPress,
            child: NoSelectTap(
              behavior: HitTestBehavior.opaque,
              onTap: onTap,
              child: Padding(padding: const EdgeInsets.symmetric(vertical: 3), child: inner),
            ),
          ),
        ),
      ),
    );
  }
}

/// 分隔線上的一句話（`.chat-divider`）：上下文已压缩、这一轮先停下…
class _Divider extends StatelessWidget {
  const _Divider(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return Row(
      children: [
        Expanded(child: Container(height: 1, color: c.border)),
        const SizedBox(width: 10),
        Text(text, style: TapText.sans(10.6786, color: c.mutedFg)),
        const SizedBox(width: 10),
        Expanded(child: Container(height: 1, color: c.border)),
      ],
    );
  }
}

/// 模型自行寫入的系統訊息、使用者訊息：跟步驟那一行同樣的字級與列高，前面是警告色的圖示；點擊展開原文。原文不是回覆，照純文字
/// 顯示，不當 Markdown 排版。
class _Fabricated extends StatelessWidget {
  const _Fabricated(this.item, {required this.open, required this.onToggle});

  final FabricatedItem item;
  final bool open;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final label = fabricatedText(item);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TraceHead(
          open: open,
          onToggle: onToggle,
          label: label,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                TapIconView(TapIcon.triangleAlert, size: 12 * k, color: c.warning),
                SizedBox(width: 5 * k),
                Flexible(child: Text(label, style: traceText(context))),
              ],
            ),
          ],
        ),
        if (open)
          Container(
            margin: EdgeInsets.only(top: 4 * k, bottom: 2 * k),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: c.bg,
              borderRadius: BorderRadius.circular(TapSizes.radiusSm),
              border: Border.all(color: c.border),
            ),
            child: Text(item.text, style: TapText.mono(11.1429, height: 17.2714, color: c.fg2)),
          ),
      ],
    );
  }
}

final _quotaErrorRe = RegExp(
  r'(?:rate[_\s-]?limit|quota|resource_exhausted|\b429\b|hit your [^\n]*limit|usage limit|额度限制)',
  caseSensitive: false,
);

/// 通知、錯誤、模型回退（`.chat-notice`）：一般通知是淡字；錯誤以柔和警示微卡呈現，觸發限額時額外標出醒目標籤。
class _Notice extends StatelessWidget {
  const _Notice({required this.icon, required this.text, required this.block, this.error = false});

  final TapIcon icon;
  final String text;
  final String block;
  final bool error;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final dark = TapTheme.of(context).dark;
    if (!error) {
      final color = c.mutedFg;
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 3),
            child: TapIconView(icon, size: 14, color: color),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: _findable(
              context,
              block,
              text,
              TapText.sans(11.6071, height: 17.9911, color: color),
              Text(text, style: TapText.sans(11.6071, height: 17.9911, color: color)),
            ),
          ),
        ],
      );
    }
    final isQuota = _quotaErrorRe.hasMatch(text);
    final accent = isQuota ? c.warning : c.destructive;
    final fg = mix(accent, dark ? 0.72 : 0.65, c.fg, space: MixSpace.oklab);
    final bg = mix(accent, dark ? 0.14 : 0.08, c.surface, space: MixSpace.oklab);
    final border = mix(accent, dark ? 0.36 : 0.28, c.border, space: MixSpace.oklab);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(TapSizes.radiusMd),
        border: Border.all(color: border),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: TapIconView(icon, size: 14, color: accent),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 2,
              children: [
                if (isQuota)
                  Text(
                    '已触发额度限制',
                    style: TapText.sans(11.1429, height: 15.0429, weight: FontWeight.w600, color: fg),
                  ),
                _findable(
                  context,
                  block,
                  text,
                  TapText.sans(11.6071, height: 17.9911, color: fg),
                  Text(text, style: TapText.sans(11.6071, height: 17.9911, color: fg)),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 思考與回顧維持介面字級；依實際畫面行數折疊（至少超出 2 行才收），收起時將「展开」疊在末行右側不另佔一行。
class _ProcessText extends StatelessWidget {
  const _ProcessText(
    this.text, {
    required this.block,
    required this.open,
    required this.onToggle,
    this.lines = 3,
    this.characters = 1200,
    this.unlimited = false,
    this.recap = false,
    this.compact = false,
    this.fade,
    this.onFileAt,
  });

  final String text;
  final String block;
  final bool open;
  final VoidCallback onToggle;
  final int lines;
  final int characters;
  final bool unlimited;
  final bool recap;
  final bool compact;
  final Color? fade;
  final void Function(String path, int? line, int? endLine)? onFileAt;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final find = ChatFindScope.of(context);
    final hit = find?.hitsBlock((key: block, text: text, markdown: true)) ?? false;
    final bg = _opaqueFade(fade ?? (recap ? c.surface : c.bg));
    return FindBlockScope(
      block: block,
      child: MarkdownView(
        text,
        face: TapText.ui,
        fontSize: recap ? 12.0714 : 11.1429,
        lineHeight: compact
            ? 1.45
            : recap
            ? 1.6
            : 1.55,
        compact: compact,
        color: recap ? c.fg2 : c.mutedFg,
        onFileAt: onFileAt,
        codeBlockTools: true,
        excerpt: unlimited || hit
            ? null
            : (
                characters: characters,
                lines: lines,
                open: open,
                wrap: true,
                fade: bg,
                toggle: _ProcessToggle(open: open, onTap: onToggle, inline: !open && bg != null),
              ),
      ),
    );
  }
}

class _ProcessToggle extends StatelessWidget {
  const _ProcessToggle({required this.open, required this.onTap, this.inline = false});

  final bool open;
  final VoidCallback onTap;
  final bool inline;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final label = open ? '收起' : '展开';
    return TouchHitPad(
      minWidth: touch ? 56 : 0,
      minHeight: touch ? 36 : 0,
      child: FocusTap(
        onTap: onTap,
        radius: TapSizes.radiusXs * 6 / 5,
        child: Semantics(
          container: true,
          button: true,
          expanded: open,
          label: label,
          onTap: onTap,
          excludeSemantics: true,
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: NoSelectTap(
              behavior: HitTestBehavior.opaque,
              onTap: onTap,
              child: inline
                  ? Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 2),
                      child: Text(
                        label,
                        style: TapText.sans(11.1429, height: 17.2714, weight: FontWeight.w500, color: c.brand),
                      ),
                    )
                  : ConstrainedBox(
                      constraints: BoxConstraints(minHeight: touch ? 34 : 0),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        widthFactor: 1,
                        child: Padding(
                          padding: const EdgeInsets.only(top: 6, bottom: 2, right: 8),
                          child: Text(
                            label,
                            style: TapText.sans(11.1429, height: 17.2714, weight: FontWeight.w500, color: c.brand),
                          ),
                        ),
                      ),
                    ),
            ),
          ),
        ),
      ),
    );
  }
}

/// CLI 在你離開時寫的回顧（Recap）：一張帶標題的小卡。
class _Recap extends StatelessWidget {
  const _Recap(this.text, {required this.block, required this.open, required this.onToggle, this.onFileAt});

  final String text;

  /// 搜尋時這一段字的位置（回顧項目是它的 key，收尾列底下的回顧另外接「:recap」）。
  final String block;
  final bool open;
  final VoidCallback onToggle;
  final void Function(String path, int? line, int? endLine)? onFileAt;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(TapSizes.radiusMd),
        border: Border.all(color: c.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '回顾',
            style: TapText.sans(10.6786, weight: FontWeight.w600, color: c.mutedFg),
          ),
          const SizedBox(height: 4),
          _ProcessText(
            text,
            block: block,
            open: open,
            onToggle: onToggle,
            recap: true,
            lines: 6,
            characters: 1800,
            onFileAt: onFileAt,
          ),
        ],
      ),
    );
  }
}

/// 工作中的膠囊（`.chat-live`）：吉祥物走路（沒有吉祥物的 CLI 是會呼吸的點）、模型（含思考強度與 Fast）、等待／壓縮狀態與第 0 秒起的用時
/// （例如「Opus 5.6 高 · 12s」），一道光從左掃到右；內容固定不隨捲動位置改變，點了回到最新或切換到對應分頁。
class LivePill extends StatefulWidget {
  const LivePill({
    super.key,
    required this.agent,
    this.model,
    this.effort,
    this.fast = false,
    this.since,
    this.status,
    this.elsewhereLabel,
    this.maxWidth,
    required this.onTap,
  });

  final String agent;
  final String? model;
  final String? effort;
  final bool fast;

  /// 這一輪從什麼時候開始（最後一次提問）；為 null 時不顯示用時且不留空位。
  final int? since;

  /// 停下來等待子代理（「等待中」）或壓縮上下文（「压缩中」）；一般工作時為 null（不寫「工作中」與目前動作）。
  final String? status;

  /// 統籌這一輪屬於另一個分頁時的簡短來源標示（如「团队动态」「对话」）；本分頁或一般會話為 null。
  final String? elsewhereLabel;

  /// 膠囊最寬不得超過此值（扣掉兩側與「回到最新」圓鈕），放不下時保留用時與分頁標示，模型名稱以省略號截斷。
  final double? maxWidth;
  final VoidCallback onTap;

  @override
  State<LivePill> createState() => _LivePillState();
}

class _LivePillState extends State<LivePill> with TickerProviderStateMixin {
  // 掃過的光 2.4 秒一趟；吉祥物 2 秒走一圈；用時對齊 since 的整秒邊界與對話最後一行同步跳秒。
  late final _glint = AnimationController(vsync: this, duration: const Duration(milliseconds: 2400))..repeat();
  late final _walk = AnimationController(vsync: this, duration: const Duration(seconds: 2))..repeat();
  Timer? _clock;

  void _scheduleClock() {
    _clock?.cancel();
    _clock = null;
    final since = widget.since;
    if (since == null) return;
    final now = clock.now().millisecondsSinceEpoch;
    _clock = Timer(nextLiveElapsedTick(since, now), () {
      if (!mounted) return;
      setState(() {});
      _scheduleClock();
    });
  }

  @override
  void initState() {
    super.initState();
    _scheduleClock();
  }

  @override
  void didUpdateWidget(covariant LivePill oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.since != widget.since) _scheduleClock();
  }

  @override
  void dispose() {
    _glint.dispose();
    _walk.dispose();
    _clock?.cancel();
    super.dispose();
  }

  /// 走路（`mascot-walk` 的八個關鍵格：往右挪、左右擺）。網頁端是 steps(1, end)，每一段停在那一格；這裡跟著螢幕的
  /// 更新率在兩格之間平滑地走（版面沿用原設計，動態平滑補間），每一段兩頭放慢，像一步一步踩。
  ({double x, double turn}) _step(double t) {
    const frames = [
      (-2.0, -6.0),
      (-1.0, 6.0),
      (0.0, -6.0),
      (1.0, 6.0),
      (2.0, -6.0),
      (1.0, 6.0),
      (0.0, -6.0),
      (-1.0, 6.0),
    ];
    final at = (t * 8).clamp(0.0, 8.0);
    final index = at.floor() % 8;
    final from = frames[index];
    final to = frames[(index + 1) % 8];
    final k = Curves.easeInOut.transform(at - at.floor());
    return (x: from.$1 + (to.$1 - from.$1) * k, turn: (from.$2 + (to.$2 - from.$2) * k) / 360);
  }

  double _measureSpan(InlineSpan span, TextScaler scaler) {
    final painter = TextPainter(text: span, textDirection: TextDirection.ltr, maxLines: 1, textScaler: scaler)
      ..layout();
    final width = painter.width;
    painter.dispose();
    return width;
  }

  ({
    TextStyle base,
    TextStyle modelStyle,
    InlineSpan? modelSpan,
    String? statusText,
    TextStyle statusStyle,
    String? timeText,
    TextStyle timeStyle,
    String? elsewhereLabel,
    TextStyle? elsewhereStyle,
  })
  _wordSpecs(TapColors c, int now, {Color? tint}) {
    final since = widget.since;
    final base = TapText.sans(11.6071, height: 16.8304, color: tint ?? c.fg2);
    // 主題的掛勾樣式：模型名稱是 `[data-part="label"]`（`.work-model`），用時是 `[data-part="time"]`（`.live-time`），都在
    // 膠囊（live-capsule）裡。
    const capsule = PartNode('live-capsule');
    final label = PartScope.resolve(context, [capsule, const PartNode('label')]);
    final timePart = PartScope.resolve(context, [capsule, const PartNode('time')]);
    final modelStyle = PartText.style(label, base);
    final modelSpan = widget.model == null
        ? null
        : TextSpan(
            style: modelStyle,
            children: [
              TextSpan(text: PartText.text(label, widget.model!)),
              if (widget.effort != null)
                TextSpan(
                  text: PartText.text(label, ' ${widget.effort}'),
                  style: TextStyle(fontSize: 9.2857, color: tint ?? c.mutedFg),
                ),
              if (widget.fast)
                TextSpan(
                  text: PartText.text(label, ' Fast'),
                  style: TextStyle(fontSize: 9.2857, fontWeight: tapWeight(FontWeight.w500), color: tint ?? c.brand),
                ),
            ],
          );
    final rawStatus = widget.status?.trim();
    final statusText = (rawStatus == null || rawStatus.isEmpty) ? null : rawStatus;
    final statusStyle = base.copyWith(fontWeight: tapWeight(FontWeight.w500));
    final timeText = since == null ? null : PartText.text(timePart, liveElapsedText(since, now));
    final timeStyle = PartText.style(
      timePart,
      base.copyWith(color: tint ?? c.mutedFg, fontFeatures: const [FontFeature.tabularFigures()]),
    );
    final rawElsewhere = widget.elsewhereLabel?.trim();
    final elsewhereLabel = (rawElsewhere == null || rawElsewhere.isEmpty) ? null : rawElsewhere;
    final elsewhereStyle = elsewhereLabel == null
        ? null
        : base.copyWith(fontWeight: tapWeight(FontWeight.w500), color: tint ?? c.brand);
    return (
      base: base,
      modelStyle: modelStyle,
      modelSpan: modelSpan,
      statusText: statusText,
      statusStyle: statusStyle,
      timeText: timeText,
      timeStyle: timeStyle,
      elsewhereLabel: elsewhereLabel,
      elsewhereStyle: elsewhereStyle,
    );
  }

  Widget _words(TapColors c, int now, {Color? tint, required double maxTextWidth}) {
    final spec = _wordSpecs(c, now, tint: tint);
    final bounded = maxTextWidth.isFinite;
    var hasModel = spec.modelSpan != null;
    final hasStatus = spec.statusText != null;
    final hasTime = spec.timeText != null;
    final hasElsewhere = spec.elsewhereLabel != null;

    if (bounded && hasModel) {
      final scaler = MediaQuery.textScalerOf(context);
      var fixedWithModel = 0.0;
      if (hasStatus) {
        fixedWithModel += 8 + _measureSpan(TextSpan(text: spec.statusText, style: spec.statusStyle), scaler);
      }
      if (hasTime) {
        fixedWithModel += 8 + 3 + 8 + _measureSpan(TextSpan(text: spec.timeText, style: spec.timeStyle), scaler);
      }
      if (hasElsewhere) {
        fixedWithModel +=
            8 + 3 + 6 + _measureSpan(TextSpan(text: spec.elsewhereLabel, style: spec.elsewhereStyle), scaler) + 2 + 11;
      }
      final minEllipsis = _measureSpan(TextSpan(text: '…', style: spec.modelStyle), scaler);
      // 僅當固定後段（狀態＋用時＋分頁標示）連一個省略號都容納不下時（例如 320px 極窄屏同時出現四段），才退讓模型欄位以避免溢位。
      if (fixedWithModel + minEllipsis > maxTextWidth + 0.5) {
        hasModel = false;
      }
    }

    Widget dot() => Container(
      width: 3,
      height: 3,
      decoration: BoxDecoration(color: tint ?? c.mutedFg.withValues(alpha: 0.55), shape: BoxShape.circle),
    );

    final modelWidget = hasModel
        ? Text.rich(
            spec.modelSpan!,
            style: spec.modelStyle,
            maxLines: 1,
            softWrap: false,
            overflow: bounded ? TextOverflow.ellipsis : TextOverflow.visible,
          )
        : null;
    final statusWidget = hasStatus
        ? Text(
            spec.statusText!,
            style: spec.statusStyle,
            maxLines: 1,
            softWrap: false,
            overflow: !hasModel && bounded ? TextOverflow.ellipsis : TextOverflow.visible,
          )
        : null;

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (modelWidget != null) ...[
          if (bounded) Flexible(fit: FlexFit.loose, child: modelWidget) else modelWidget,
          if (hasStatus) const SizedBox(width: 8),
        ],
        if (statusWidget != null)
          if (!hasModel && bounded) Flexible(fit: FlexFit.loose, child: statusWidget) else statusWidget,
        if (hasTime) ...[
          if (hasModel || hasStatus) ...[const SizedBox(width: 8), dot(), const SizedBox(width: 8)],
          Text(spec.timeText!, style: spec.timeStyle, maxLines: 1, softWrap: false),
        ],
        if (hasElsewhere) ...[
          if (hasModel || hasStatus || hasTime) ...[const SizedBox(width: 8), dot(), const SizedBox(width: 6)],
          Text(spec.elsewhereLabel!, style: spec.elsewhereStyle, maxLines: 1, softWrap: false),
          const SizedBox(width: 2),
          TapIconView(TapIcon.chevronRight, size: 11, color: tint ?? c.brand),
        ],
      ],
    );
  }

  /// 讀屏標籤保留「工作中」（或「等待中」「压缩中」），不包含每秒變動的用時，避免 liveRegion 每秒重報。
  String get _semanticLabel {
    final elsewhereLabel = widget.elsewhereLabel;
    final action = elsewhereLabel == null ? '回到最新' : '查看$elsewhereLabel中的当前进展';
    final modelText = widget.model == null ? null : [widget.model!, ?widget.effort, if (widget.fast) 'Fast'].join(' ');
    return [action, ?modelText, widget.status ?? '工作中', ?elsewhereLabel].join('，');
  }

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final now = clock.now().millisecondsSinceEpoch;
    // 像素小圖關掉時是原本會呼吸的圓點（`.live-dot`）。
    final mascot = ViewPrefs.mascotsOf(context) ? cliOf(widget.agent)?.mascot : null;
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusPill,
      child: Semantics(
        liveRegion: true,
        button: true,
        label: _semanticLabel,
        child: GestureDetector(
          onTap: widget.onTap,
          // 視覺文字會依寬度截斷，排除子層語意以確保讀屏始終念出穩定完整標籤且保留點擊語意。
          child: ExcludeSemantics(
            // 主題的掛勾樣式（`[data-part="live-capsule"]`）：底、框、陰影、毛玻璃；裡面的字與吉祥物照核心的。
            child: ThemePart(
              part: 'live-capsule',
              builder: (context, part) => _capsule(context, c, dark, part, mascot, now),
            ),
          ),
        ),
      ),
    );
  }

  Widget _capsule(BuildContext context, TapColors c, bool dark, PartStyle part, String? mascot, int now) {
    final radius = BorderRadius.circular(TapSizes.radiusPill);
    final border = Border.all(color: mix(c.brand, dark ? 0.26 : 0.16, c.border));
    final gradient = LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: [mix(c.brand, dark ? 0.14 : 0.06, c.bg), mix(c.brand, dark ? 0.07 : 0.02, c.bg)],
    );
    final themeShadows = TapTheme.of(context).shadows;
    final surface = PartSurface(
      part,
      color: const Color(0x00000000),
      border: border,
      radius: radius,
      shadows: themeShadows.shadowFloat,
      inset: themeShadows.floatInset,
      current: c.fg,
      gradient: gradient,
    );
    final spec = _wordSpecs(c, now);
    final hasWords =
        spec.modelSpan != null || spec.statusText != null || spec.timeText != null || spec.elsewhereLabel != null;
    Widget glintWords(double maxTextWidth) => Stack(
      children: [
        _words(c, now, maxTextWidth: maxTextWidth),
        Positioned.fill(
          child: AnimatedBuilder(
            animation: _glint,
            builder: (context, child) => ShaderMask(
              blendMode: BlendMode.dstIn,
              shaderCallback: (rect) {
                final left = rect.width * (-0.4 + 1.4 * _glint.value);
                return const LinearGradient(
                  colors: [Color(0x00000000), Color(0xff000000), Color(0xff000000), Color(0x00000000)],
                  stops: [0, 0.35, 0.65, 1],
                ).createShader(Rect.fromLTWH(left, 0, rect.width * 0.4, rect.height));
              },
              child: child,
            ),
            child: ExcludeSemantics(
              child: _words(c, now, tint: mix(c.brand, 0.6, c.fg), maxTextWidth: maxTextWidth),
            ),
          ),
        ),
      ],
    );
    return LayoutBuilder(
      builder: (context, outer) {
        final bounded = widget.maxWidth != null || outer.maxWidth.isFinite;
        return partBackdrop(
          part,
          radius: surface.radius ?? radius,
          child: Container(
            constraints: widget.maxWidth == null ? null : BoxConstraints(maxWidth: widget.maxWidth!),
            padding: EdgeInsets.fromLTRB(13, 7, hasWords ? 16 : 13, 7),
            decoration: part.isEmpty
                ? BoxDecoration(
                    borderRadius: radius,
                    border: border,
                    gradient: gradient,
                    boxShadow: themeShadows.shadowFloat,
                  ).withInset(themeShadows.floatInset)
                : surface.decoration(context),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (mascot != null)
                  AnimatedBuilder(
                    animation: _walk,
                    builder: (context, child) {
                      final step = _step(_walk.value);
                      return Transform.translate(
                        offset: Offset(step.x, 0),
                        child: Transform.rotate(angle: step.turn * 2 * 3.141592653589793, child: child),
                      );
                    },
                    child: MascotView(Mascot.named(mascot), width: 19, height: 12),
                  )
                else
                  _Breath(color: c.brandFill),
                if (hasWords) ...[
                  const SizedBox(width: 9),
                  // 一道紫光：上面疊一份紫色的整行，只露出一扇從左走到右的窗（窗寬是字寬的 40%，兩邊淡出）。
                  if (bounded)
                    Flexible(
                      fit: FlexFit.loose,
                      child: LayoutBuilder(builder: (context, textBox) => glintWords(textBox.maxWidth)),
                    )
                  else
                    glintWords(double.infinity),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

/// 會呼吸的點（`.live-dot`）：7 見方，外圈 1.8 秒放大淡出。
class _Breath extends StatefulWidget {
  const _Breath({required this.color});

  final Color color;

  @override
  State<_Breath> createState() => _BreathState();
}

class _BreathState extends State<_Breath> with SingleTickerProviderStateMixin {
  late final _ring = AnimationController(vsync: this, duration: const Duration(milliseconds: 1800))..repeat();

  @override
  void dispose() {
    _ring.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SizedBox(
    width: 7,
    height: 7,
    child: AnimatedBuilder(
      animation: _ring,
      builder: (context, _) {
        final t = const Cubic(0.2, 0.6, 0.3, 1).transform(_ring.value);
        return Stack(
          clipBehavior: Clip.none,
          children: [
            Transform.scale(
              scale: 1 + 1.8 * t,
              child: Opacity(
                opacity: 0.55 * (1 - t),
                child: DecoratedBox(
                  decoration: BoxDecoration(color: widget.color, shape: BoxShape.circle),
                ),
              ),
            ),
            DecoratedBox(
              decoration: BoxDecoration(color: widget.color, shape: BoxShape.circle),
            ),
          ],
        );
      },
    ),
  );
}

/// 對話清單的走法：照位置排（ReadingOrder），走到已建出的最上面、最下面時先捲（見 [_ConversationState._revealFocus]）。
class _ChatTraversal extends ReadingOrderTraversalPolicy {
  _ChatTraversal(this._state);

  final _ConversationState _state;

  @override
  bool next(FocusNode currentNode) => _state._revealFocus(currentNode, up: false) || super.next(currentNode);

  @override
  bool previous(FocusNode currentNode) => _state._revealFocus(currentNode, up: true) || super.previous(currentNode);
}

/// 對話視圖裡照「你的訊息」畫的泡泡（團隊頁直接發給成員、不在統籌紀錄裡的訊息）：跟對話裡的一樣，
/// 很長時收起、點了展開，可以選字。
class ChatUserBubble extends StatefulWidget {
  const ChatUserBubble({super.key, required this.id, required this.text, this.at, this.onEditPrompt});

  /// 穩定的鍵（展開狀態跟著它）。
  final String id;
  final String text;
  final int? at;
  final void Function(String text)? onEditPrompt;

  @override
  State<ChatUserBubble> createState() => _ChatUserBubbleState();
}

class _ChatUserBubbleState extends State<ChatUserBubble> {
  var _open = false;

  @override
  Widget build(BuildContext context) => _UserBubble(
    item: UserItem(key: widget.id, at: widget.at, text: widget.text),
    images: null,
    open: _open,
    onToggle: () => setState(() => _open = !_open),
    onEditPrompt: widget.onEditPrompt,
  );
}

/// 新建或喚醒會話首輪尚未落入逐字稿時，緊接在樂觀首條使用者氣泡下方呈現的啟動進度卡。
class _StartupStageCard extends StatelessWidget {
  const _StartupStageCard({
    required this.agent,
    required this.connecting,
    this.startupPrompt,
    this.trusting = false,
    this.onTerminal,
    this.onTrust,
  });

  final String agent;
  final bool connecting;
  final String? startupPrompt;
  final bool trusting;
  final VoidCallback? onTerminal;
  final VoidCallback? onTrust;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final px = cssPx(context);
    final waitingConfirm = startupPrompt != null && startupPrompt!.isNotEmpty;
    final message = waitingConfirm
        ? 'CLI 正在等待目录信任或启动确认'
        : connecting
        ? '正在连接会话进程…'
        : '正在准备 ${agentName(agent)} 会话环境，即将送达首条消息…';
    final borderColor = waitingConfirm ? mix(c.warning, 0.45, c.border, space: MixSpace.oklab) : c.border;
    final fillColor = waitingConfirm ? c.warningSoft : c.surface;
    final hasActions = waitingConfirm && (onTrust != null || onTerminal != null);

    return Semantics(
      liveRegion: true,
      child: Align(
        alignment: Alignment.centerLeft,
        child: Container(
          padding: EdgeInsets.symmetric(horizontal: 12 * px, vertical: 10 * px),
          decoration: surfaceDecoration(
            context,
            paint: null,
            color: fillColor,
            border: Border.all(color: borderColor, width: px),
            borderRadius: BorderRadius.circular(TapSizes.radiusMd * px),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (waitingConfirm)
                    TapIconView(TapIcon.circleAlert, size: 15 * px, color: c.warning)
                  else
                    RepaintBoundary(
                      child: Spinner(size: 14 * px, color: c.brand),
                    ),
                  SizedBox(width: 8 * px),
                  Flexible(
                    child: Text(
                      message,
                      style: TapText.sans(
                        12.0714,
                        height: 18.5,
                        weight: waitingConfirm ? FontWeight.w500 : FontWeight.w400,
                        color: waitingConfirm ? c.fg : c.fg2,
                      ),
                    ),
                  ),
                ],
              ),
              if (hasActions) ...[
                SizedBox(height: 8 * px),
                Wrap(
                  spacing: 8 * px,
                  runSpacing: 6 * px,
                  children: [
                    if (onTrust != null)
                      TapButton(
                        label: '允许并继续',
                        icon: TapIcon.check,
                        iconSize: 14 * px,
                        primary: true,
                        spin: trusting,
                        onPressed: trusting ? null : onTrust,
                      ),
                    if (onTerminal != null)
                      TapButton(label: '查看终端', icon: TapIcon.squareTerminal, iconSize: 14 * px, onPressed: onTerminal),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
