// 會話的輸入卡（手機版）。對應 web/src/Composer.tsx 與 styles.css 的 .composer、.composer-row、.tool-button、
// .send-button、.steer-button、.option-chip.is-inline、.composer-confirm（手機的覆寫在 @media (max-width: 760px)）。
// 數字照網頁端量的（402 寬的手機，介面縮放 13/14）：外框圓角 14；輸入框字 13、行高 1.55、留白 9 12 2、最矮 33.43；
// 下面一排留白 0 6 6，按鈕 31.6 見方。輸入框打「/」列出斜杠命令、打「@」列出專案的檔案（logic/mention.dart），清單浮在
// 輸入卡上方。像素寵物、「+」的選單、待發送清單在會話畫面接上（session_screen.dart）。
// 插件槽（lib/plugins/composer_addons.dart）：浮在右上方的提示、輸入框下方、送出鍵左邊三個位置與送出前的處理（繁體轉換）。
// 上傳的檔案與圖片在輸入框裡畫成行內的小膠囊（composer_pills.dart，換算見 lib/logic/pill_field.dart）：草稿（[Composer.controller]，
// 會話畫面、插件、送出看到的）照舊是路徑本身，輸入框自己的控制器裡一顆小膠囊是一個字元，兩邊在這裡同步。
// 還沒做的：輸入紀錄（上下鍵）。
import 'dart:async';
import 'dart:convert' show utf8;
import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../../logic/agent_kinds.dart';
import '../../logic/composer.dart';
import '../../logic/keys.dart';
import '../../logic/mention.dart';
import '../../logic/pill_field.dart';
import '../../logic/view_prefs.dart' show composerHint, sendHint;
import '../../platform/paste_files.dart';
import '../../state/page_trace.dart';
import '../../plugins/composer_addons.dart';
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../theme/theme_paint.dart';
import '../../ui/controls.dart';
import '../../ui/cursor_blink.dart';
import '../../ui/float_portal.dart';
import '../../ui/form.dart' show hitOf;
import '../../ui/icon.dart';
import '../../ui/ime_commit.dart' show ImeCommitSkip, committedText;
import '../../ui/key_focus.dart';
import '../../ui/keyboard_bar.dart' show KeyboardBarAction, KeyboardBarScope;
import '../../ui/press_fill.dart';
import '../../ui/sheet.dart' show showSheet;
import '../../ui/theme_part.dart';
import '../../ui/theme_surface.dart';
import '../../ui/toast.dart' show showToast;
import '../../ui/ui_scale.dart';
import '../../ui/view_prefs.dart';
import 'command_sheet.dart' show showCommandSheet;
import 'composer_pills.dart';
import 'slash_suggestions.dart';

/// 送出鍵與 ⚡ 的動作：照常送出、只粘貼、排隊、插入當前回合、保存編輯。
enum _Action { send, paste, queue, steer, save }

/// 輸入卡裡打 @ 引用檔案用的清單（網頁端 Composer.tsx 的 MentionSource，見 logic/mention.dart）。
class MentionSource {
  const MentionSource({required this.files, required this.changed, required this.load});

  /// 專案的檔案清單；還沒讀時是 null（打了 @ 才叫 [load] 去讀）。
  final List<String>? files;

  /// 這段時間改過的檔案（未提交的改動，刪掉的不算）：還沒打字時先列它們。
  final List<String> changed;
  final VoidCallback load;
}

/// 輸入卡 @ 浮出清單的自訂項目（例如團隊頁的 @ 成員；樣式、動畫與鍵盤操作沿用既有的 @ 浮出清單）。
class ComposerMentionItem {
  const ComposerMentionItem({
    required this.insert,
    required this.label,
    required this.title,
    this.hint,
    this.leading,
    this.afterTitle,
  });

  /// 選中後接在 `@` 後面的文字（插入成 `@$insert `）。
  final String insert;

  /// 無障礙名稱。
  final String label;

  /// 主要顯示名稱。
  final String title;

  /// 右側狀態說明（例如成員狀態「工作中」「待命」）。
  final String? hint;

  /// 左側圖示（例如 AgentIcon）。
  final Widget? leading;

  /// 名稱旁的附屬小圖示（例如團隊成員的上下文與額度圖示）。
  final Widget? afterTitle;
}

/// 依 `@` 後面的查詢字回傳要列出的自訂項目；沒給時沿用 [MentionSource] 的專案檔案清單。
typedef ComposerMentionQuery = List<ComposerMentionItem> Function(String query);

/// CLI 的名稱：有適配器的照它的名字，終端寫「终端」，其他的照 ID（web/src/connection.ts 的 agentName；
/// 加進來的 CLI 的名稱要等後端 /info 的清單搬過來）。
String agentName(String agent) => cliOf(agent)?.name ?? (isShell(agent) ? '终端' : agent);

class Composer extends StatefulWidget {
  const Composer({
    super.key,
    required this.agent,
    required this.controller,
    required this.focusNode,
    required this.canInput,
    required this.blocked,
    required this.busy,
    required this.working,
    required this.pending,
    required this.onSend,
    required this.onInterrupt,
    this.onQueue,
    this.onSteer,
    this.onAdd,
    this.add,
    this.showAdd = true,
    this.placeholder,
    this.inputLabel = '会话输入',
    this.onDirect,
    this.commands = const [],
    this.onRunCommand,
    this.mention,
    this.mentionItems,
    this.lead,
    this.trail,
    this.arrived = false,
    this.aside,
    this.editing,
    this.onSaveEdit,
    this.onCancelEdit,
    this.onDispatch,
    this.history,
    this.onPasteFiles,
    this.addons = const [],
    this.addonsInMenu = false,
    this.onBeforeSend,
    this.onAfterSend,
    this.onSendStarted,
    this.onSendSettled,
    this.modifiers = noModifiers,
    this.onModifiers,
    this.onRaw,
    this.onPassKey,
    this.onPill,
    this.onAnnotatePill,
    this.pillImage,
    this.flatTop = false,
    this.onPickCommand,
    this.offlineStashable = false,
    this.onOfflineStash,
  });

  final String agent;

  /// 上面接著工作小卡（work_dock.dart，`.chat-tasks`）：上面兩角變直角，小卡的下緣就是輸入卡的上緣。
  final bool flatTop;

  /// 草稿：會話畫面拿著（切到別的會話再回來還在）。
  final TextEditingController controller;
  final FocusNode focusNode;
  final bool canInput;

  /// 不能輸入時提示的原因（「正在连接…」「会话已结束」）；輸入權在另一台時是空的（上面蓋著「切换到这台」）。
  final String blocked;

  /// CLI 在工作：輸入框空著時送出鍵變成中斷。
  final bool busy;

  /// CLI 在工作或在等你選：送出改成排隊（這一輪結束再送），旁邊的 ⚡ 現在就送進 CLI。
  final bool working;

  /// CLI 剛提醒過、可能正在等你選：直接送出前先確認（回車可能直接選中選項）。
  final bool pending;

  /// 送出（`enter` 為假時只粘貼）：送成了傳回 true，草稿清空。
  final Future<bool> Function(String text, bool enter) onSend;
  final VoidCallback onInterrupt;
  final Future<bool> Function(String text)? onQueue;
  final Future<bool> Function(String text)? onSteer;

  /// 「+」更多輸入方式。
  final VoidCallback? onAdd;

  /// 換掉左下角的「+」（會彈出「更多输入方式」選單的那一顆，見 add_menu.dart）。
  final Widget? add;

  /// 是否顯示左下角的「+」按鈕（團隊頁尚未接上附件與斜線命令時關閉）。
  final bool showAdd;

  /// 自訂空白提示文字（沒給時照會話的 CLI 決定）；電腦版照樣自動接上回車送出提示。
  final String? placeholder;

  /// 輸入框的無障礙名稱。
  final String inputLabel;

  /// 「+」旁邊的「直接键入」：終端與加進來的 CLI（沒有對話紀錄的）常要直接操作互動畫面，這一顆留在外面（網頁端
  /// Composer.tsx 的 `terminalLike(agent)` 那一顆；「+」選單裡照樣也有）。有對話紀錄的 CLI、沒給時沒有這一顆。
  final VoidCallback? onDirect;

  /// 斜杠命令（內建的與執行機器上讀得到的）：輸入框打「/」時在輸入卡上方列出對得上的。
  final List<SlashCommand> commands;

  /// 選了會打開 CLI 畫面、或只印出結果的命令：直接送出（其他的放進輸入框補參數）。
  final ValueChanged<SlashCommand>? onRunCommand;

  /// 打 @ 引用檔案（有對話紀錄的 CLI 才有；終端沒有）。
  final MentionSource? mention;

  /// 打 @ 列出自訂項目（例如團隊頁的 @ 成員清單）；給了時優先於 [mention]。
  final ComposerMentionQuery? mentionItems;

  /// 左下、加號旁邊的設定（審批模式）。
  final Widget? lead;

  /// 右下、送出鍵左邊的設定（模型與思考強度）。
  final Widget? trail;

  /// 剛從另一台切過來：外圈亮一下紫光（`.dock-input.is-arrived .composer`，900ms）。
  final bool arrived;

  /// 放在輸入卡頂端的內容（待發送清單）。
  final Widget? aside;

  /// 正在編輯排隊的第幾則（從 1 起算）：送出鍵改成保存。
  final int? editing;
  final Future<bool> Function(String text)? onSaveEdit;

  /// 取消修改（「取消」，實體鍵盤按 Esc 也是：網頁端 Composer.tsx 的 keyDown）。
  final VoidCallback? onCancelEdit;

  /// 把草稿派給新的會話做（「+」的「派给新会话…」；實體鍵盤 ⌘／Ctrl＋Shift＋回車，網頁端 Composer.tsx 的 keyDown）。終端
  /// 會話沒有（null）。
  final VoidCallback? onDispatch;

  /// 送過的訊息（實體鍵盤的 ↑、↓ 取回，網頁端 Composer.tsx 的 history、onHistory）：會話畫面照會話給一份（記在工作區，
  /// 切到別的會話再回來還在），送成了、排進佇列了由它記下；沒給時沒有歷史。
  final ValueNotifier<HistoryState>? history;

  /// 在輸入框貼上的截圖或檔案（網頁端 Composer.tsx 的 onPaste，見 lib/platform/paste_files.dart）：會話畫面跟「+」的上傳一樣
  /// 存進專案、引用接在草稿後面。沒給時只能貼文字。
  final ValueChanged<List<PastedFile>>? onPasteFiles;

  /// 插件在這個輸入卡上的部分（lib/plugins/composer_addons.dart）：浮在右上方的提示、輸入框下方、送出鍵左邊三個位置，
  /// 與送出前的處理。由會話畫面建立、收掉。
  final List<ComposerAddon> addons;

  /// 宿主已在狀態列提供插件子選單。新會話與附屬欄位沒有狀態列，仍保留原本的工具鍵。
  final bool addonsInMenu;

  /// 送出前由宿主鎖定目標並傳回要參與 [prepareSendWith] 的插件（例如團隊頁先決定收件人再照收件人 CLI 轉換）。
  final List<ComposerAddon> Function(String draft)? onBeforeSend;

  /// 送出流程收尾時（無論成功、取消或失敗）通知宿主解除鎖定。
  final VoidCallback? onAfterSend;

  /// 送出開始且即將清空輸入框前通知宿主記錄待送原文，避免送出期間把本機草稿存檔覆寫成空字串。
  final ValueChanged<String>? onSendStarted;

  /// 送出結束時通知擁有控制器與草稿存檔的宿主收尾：成功時寫回真正草稿，失敗或取消時放回原文（仍掛載放回控制器，
  /// 已卸載寫回存檔）。提供此回呼時由宿主負責放回，輸入卡不再重複放回。
  final void Function(String original, bool sent)? onSendSettled;

  /// 鍵帽黏著的 Ctrl、Alt（網頁端 Composer 的 modifiers）：打的下一個字不寫進草稿，套上修飾鍵直接送進終端（[onRaw]，
  /// 能輸入時才送），黏著的鍵放開（[onModifiers]）。
  final Modifiers modifiers;
  final ValueChanged<Modifiers>? onModifiers;
  final ValueChanged<String>? onRaw;

  /// CLI 在等你選、對話視圖露出了小終端（網頁端的 onPassKey）：輸入框是空的時候，方向鍵、回車、Esc、Tab 直接轉給 CLI，
  /// 不用切到終端；螢幕鍵盤的換行鍵當成回車。有字時照常是輸入框自己的按鍵。
  final ValueChanged<KeyId>? onPassKey;

  /// 點了輸入框裡的小膠囊（網頁端 Composer.tsx 的 pillSource.open）：那一個引用（`from` 是它現在在草稿裡的位置）與小膠囊在
  /// 畫面上的範圍（全域座標），會話畫面從它下方彈出「标注…」「移除…」。點的這一下不交給輸入框（不移動游標、不搶焦點）。
  final void Function(Pill pill, Rect anchor)? onPill;

  /// 圖片小膠囊的縮圖：上傳的那個檔案的內容（這次上傳的直接給，其他的向伺服器要，網頁端的 pillSource.url、resolve）。
  final Future<Uint8List> Function(String path)? pillImage;

  /// 手機端附件橫條點擊圖片時直接開啟標注（未提供時回退至 [onPill]）。
  final ValueChanged<Pill>? onAnnotatePill;

  /// 從鍵盤條「/」開啟全屏斜杠命令面板並選擇命令時的回呼（未提供時沿用輸入框接受邏輯）。
  final ValueChanged<SlashCommand>? onPickCommand;

  /// 斷線時是否允許暫存草稿待恢復連線後自動發送（地鐵離線暫存）。
  final bool offlineStashable;

  /// 斷線暫存待發回呼。
  final ValueChanged<String>? onOfflineStash;

  @override
  State<Composer> createState() => _ComposerState();
}

/// 轉給 CLI 的按鍵（網頁端 Composer.tsx 的 PASS_KEYS）。
final _passKeys = {
  LogicalKeyboardKey.arrowUp: KeyId.up,
  LogicalKeyboardKey.arrowDown: KeyId.down,
  LogicalKeyboardKey.arrowLeft: KeyId.left,
  LogicalKeyboardKey.arrowRight: KeyId.right,
  LogicalKeyboardKey.enter: KeyId.enter,
  LogicalKeyboardKey.numpadEnter: KeyId.enter,
  LogicalKeyboardKey.escape: KeyId.esc,
  LogicalKeyboardKey.tab: KeyId.tab,
};

/// 輸入框打的字先經過這裡（網頁端 Composer.tsx 的 beforeInput；Flutter 沒有 beforeinput，比對前後的字找出插入的）：
/// - 鍵帽的 Ctrl、Alt 黏著：插入的最後一個字套上修飾鍵直接送進終端，不寫進草稿（拼音組字的第一個字母也一樣，組字
///   跟著取消），黏著的鍵放開；
/// - 露出小終端、輸入框是空的：螢幕鍵盤的換行鍵（iOS 的 Safari 送出 Enter 的 keydown，網頁端照 onPassKey 轉給 CLI）
///   當成回車轉給 CLI，草稿照舊是空的。實體鍵盤的方向鍵、回車在 [_ComposerState._menuKey]。
class _KeyFormatter extends TextInputFormatter {
  _KeyFormatter(this.state);

  final _ComposerState state;

  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    final widget = state.widget;
    final inserted = insertedText(oldValue.text, newValue.text);
    if (inserted.isEmpty) return newValue;
    final modifiers = widget.modifiers;
    if (modifiers.ctrl || modifiers.alt) {
      if (widget.canInput) widget.onRaw?.call(applyModifiers(lastCharacter(inserted), modifiers));
      widget.onModifiers?.call(noModifiers);
      return oldValue.copyWith(composing: TextRange.empty);
    }
    final pass = widget.onPassKey;
    if (pass != null && oldValue.text.isEmpty && newValue.text == '\n') {
      if (!state._sending) pass(KeyId.enter);
      return oldValue.copyWith(composing: TextRange.empty);
    }
    return newValue;
  }
}

class _ComposerState extends State<Composer> with TickerProviderStateMixin {
  var _sending = false;
  late final _arrive = AnimationController(vsync: this, duration: const Duration(milliseconds: 900))
    ..addListener(() => setState(() {}));

  /// CLI 剛提醒過還沒回應時，要確認的是哪個動作（照常送出或插入當前回合）。
  _Action? _confirm;

  /// 斜杠建議、@ 引用的清單裡選中的那一項；兩種清單浮在輸入卡上方的同一層（同時只會有一種）。
  var _selected = 0;
  var _picked = 0;
  final _menu = FloatPortalController();
  final _link = LayerLink();
  final _cardKey = GlobalKey();
  final _mentionRowKeys = <int, GlobalKey>{};

  /// 停止鍵 600ms 防誤觸：僅於剛進入 [Composer.busy] 時計算一次，打字期間不重設。
  var _stopArmed = false;
  Timer? _stopArmTimer;

  /// 上次超長貼上提示的時間，避免連續貼上重複彈出。
  DateTime? _lastOverflowAt;

  /// 鍵盤條快捷動作快取，避免輸入法每次擊鍵重複建立清單。
  ({bool slash, bool mention, bool history, bool hasHistory, bool enterSends, bool canPaste})? _barKey;
  List<KeyboardBarAction> _barActions = const [];

  /// 清單冒出來（`rise-in`：TapMotion.fast，從下面 6 淡入）。
  late final _rise = AnimationController(vsync: this, duration: TapMotion.fast);

  /// 按 Esc 收起的是哪一個 @（它的位置）：同一個 @ 不再列出，字留著。
  int? _dismissed;

  /// 按返回鍵收起的是哪一段斜杠輸入：字留著、同一個文字不再列出，改動草稿後重新匹配。
  String? _slashDismissed;

  /// 上一次的草稿：草稿變了才把選中的那一項放回第一個（只移動游標不算）。
  late var _text = widget.controller.text;

  /// 插件浮在輸入卡右上方的提示（`.zhtw-note-anchor`）：另一層。
  final _notes = FloatPortalController();

  /// 輸入框自己的控制器：小膠囊是一個字元（lib/logic/pill_field.dart），跟草稿（[Composer.controller]）兩邊同步，[_syncing]
  /// 擋住同步時又回頭通知自己。
  final _codes = PillCodes();
  late final _field = PillFieldController(_codes);
  var _syncing = false;

  /// 圖片小膠囊的縮圖：讀到的（路徑 → 內容）、讀過的（讀不到的不再讀：每打一個字都會重畫小膠囊）。
  final _thumbs = <String, Uint8List>{};
  final _thumbAsked = <String>{};

  /// 輸入框的字變了（打字、刪除、貼上、撤銷）：換成草稿交給會話畫面，選取與組字的範圍換成草稿裡的位置。
  void _fieldChanged() {
    if (_syncing) return;
    final next = pillFieldToDraftValue(_codes, _field.value);
    if (next == widget.controller.value) return;
    _syncing = true;
    try {
      widget.controller.value = next;
    } finally {
      _syncing = false;
    }
  }

  /// 草稿從外面換了（會話畫面插入、上傳、插件換字、送出後清空）：上傳引用換成小膠囊，選取的位置換成輸入框裡的（落在引用
  /// 中間的算到近的那一邊）。
  void _draftChanged() {
    if (_syncing) return;
    final next = draftToPillFieldValue(_codes, widget.controller.value);
    if (next == _field.value) return;
    _syncing = true;
    try {
      _field.value = next;
    } finally {
      _syncing = false;
    }
  }

  /// 圖片小膠囊的縮圖：讀到了就給；還沒讀過就去讀（讀到了重畫）。
  Uint8List? _thumb(String path) {
    final known = _thumbs[path];
    final load = widget.pillImage;
    if (known != null || load == null || !_thumbAsked.add(path)) return known;
    load(path).then((bytes) {
      if (mounted) setState(() => _thumbs[path] = bytes);
    }, onError: (Object _) {});
    return null;
  }

  void _copy({required bool cut}) => copyPillFieldSelection(field: _field, cut: cut, canCut: widget.canInput);

  Widget _contextMenu(BuildContext context, EditableTextState state) => buildPillFieldContextMenu(
    context,
    state,
    field: _field,
    canEdit: widget.canInput,
    acceptPasteFiles: widget.onPasteFiles != null,
  );

  void _armStop() {
    _stopArmTimer?.cancel();
    _stopArmed = false;
    _stopArmTimer = Timer(const Duration(milliseconds: 600), () {
      _stopArmTimer = null;
      if (mounted && widget.busy) setState(() => _stopArmed = true);
    });
  }

  void _disarmStop() {
    _stopArmTimer?.cancel();
    _stopArmTimer = null;
    _stopArmed = false;
  }

  void _historyChanged() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    PasteFiles.listen();
    _draftChanged();
    _field.addListener(_fieldChanged);
    widget.controller.addListener(_draftChanged);
    widget.controller.addListener(_changed);
    widget.focusNode.addListener(_changed);
    widget.focusNode.addListener(_pasteTarget);
    widget.focusNode.addListener(_traceFocus);
    widget.history?.addListener(_historyChanged);
    if (widget.busy) _armStop();
    for (final addon in widget.addons) {
      addon.addListener(_addonChanged);
    }
    if (widget.addons.isNotEmpty) WidgetsBinding.instance.addPostFrameCallback((_) => _syncNotes());
    _pasteTarget();
  }

  /// 有焦點、能輸入、會話畫面收檔案時，系統的「粘贴」與網頁的 paste 事件裡的檔案交給這個輸入卡（PasteFiles）。
  /// 網頁版的頁面診斷：輸入卡拿到、失去焦點（state/page_trace.dart）。
  void _traceFocus() => PageTrace.instance.composerFocus(widget.focusNode.hasFocus);

  void _pasteTarget() {
    if (widget.onPasteFiles != null && widget.canInput && widget.focusNode.hasFocus) {
      PasteFiles.focus(this, _pasted);
    } else {
      PasteFiles.blur(this);
    }
  }

  void _pasted(List<PastedFile> files) {
    if (mounted && widget.canInput) widget.onPasteFiles?.call(files);
  }

  /// 插件的內容變了：重畫，提示跟著浮出或收起。
  void _addonChanged() {
    if (!mounted) return;
    setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncNotes());
  }

  void _syncNotes() {
    if (!mounted) return;
    final show = widget.addons.any((addon) => addon.note(context) != null);
    if (show && !_notes.isShowing) {
      _notes.show();
    } else if (!show && _notes.isShowing) {
      _notes.hide();
    }
  }

  @override
  void didUpdateWidget(Composer old) {
    super.didUpdateWidget(old);
    if (old.controller != widget.controller) {
      old.controller.removeListener(_draftChanged);
      old.controller.removeListener(_changed);
      widget.controller.addListener(_draftChanged);
      widget.controller.addListener(_changed);
      _draftChanged();
    }
    if (old.focusNode != widget.focusNode) {
      old.focusNode.removeListener(_changed);
      old.focusNode.removeListener(_pasteTarget);
      old.focusNode.removeListener(_traceFocus);
      widget.focusNode.addListener(_changed);
      widget.focusNode.addListener(_pasteTarget);
      widget.focusNode.addListener(_traceFocus);
    }
    if (old.history != widget.history) {
      old.history?.removeListener(_historyChanged);
      widget.history?.addListener(_historyChanged);
    }
    if (widget.busy && !old.busy) {
      _armStop();
    } else if (!widget.busy && old.busy) {
      _disarmStop();
    }
    _pasteTarget();
    if (!identical(old.addons, widget.addons)) {
      for (final addon in old.addons) {
        addon.removeListener(_addonChanged);
      }
      for (final addon in widget.addons) {
        addon.addListener(_addonChanged);
      }
      WidgetsBinding.instance.addPostFrameCallback((_) => _syncNotes());
    }
    if (!widget.pending) _confirm = null;
    if (widget.arrived && !old.arrived) _arrive.forward(from: 0);
    // 檔案清單讀到了、能不能輸入變了：清單跟著浮出或收起。
    if (_floating != _menu.isShowing) WidgetsBinding.instance.addPostFrameCallback((_) => _syncMenu());
  }

  @override
  void dispose() {
    _field.removeListener(_fieldChanged);
    _field.dispose();
    widget.controller.removeListener(_draftChanged);
    widget.controller.removeListener(_changed);
    widget.focusNode.removeListener(_changed);
    widget.focusNode.removeListener(_pasteTarget);
    widget.focusNode.removeListener(_traceFocus);
    widget.history?.removeListener(_historyChanged);
    _stopArmTimer?.cancel();
    PasteFiles.blur(this);
    for (final addon in widget.addons) {
      addon.removeListener(_addonChanged);
    }
    _arrive.dispose();
    _rise.dispose();
    super.dispose();
  }

  void _changed() {
    final text = widget.controller.text;
    if (text != _text) {
      _text = text;
      _selected = 0;
      _picked = 0;
      _slashDismissed = null;
    }
    setState(() {});
    // 斜杠建議、@ 引用跟著草稿與游標：有對得上的時浮出，沒有就收起。
    if (_floating != _menu.isShowing) WidgetsBinding.instance.addPostFrameCallback((_) => _syncMenu());
    // 正在打 @、還沒讀過專案的檔案：這時才去讀。
    if (widget.mentionItems == null && _mentioning != null && widget.mention?.files == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _mentioning != null) widget.mention?.load();
      });
    }
  }

  void _syncMenu() {
    if (!mounted) return;
    final show = _floating;
    if (show && !_menu.isShowing) {
      _menu.show();
      _rise.forward(from: 0);
    } else if (!show && _menu.isShowing) {
      _menu.hide();
    }
    setState(() {});
  }

  /// 輸入卡上方浮著清單：有對得上的斜杠命令，或正在打 @（有對得上的自訂項目、檔案，或檔案清單還在讀）。
  bool get _floating {
    if (_suggestions.isNotEmpty) return true;
    final mention = _mentioning;
    if (mention == null) return false;
    if (widget.mentionItems != null) return widget.mentionItems!(mention.query).isNotEmpty;
    return widget.mention!.files == null || _mentionList(mention).isNotEmpty;
  }

  /// 對得上草稿的斜杠命令（網頁端 Composer.tsx 的 suggestions）：能輸入時才列；先剝除 iOS 拼音組字分隔符 U+2006。
  List<SlashCommand> get _suggestions {
    if (!widget.canInput || !widget.focusNode.hasFocus || _editing) return const [];
    final normalized = committedText(widget.controller.value).replaceAll('\u2006', '');
    if (_slashDismissed != null && _slashDismissed == normalized) return const [];
    return slashMatches(widget.commands, normalized);
  }

  /// 系統返回鍵收起浮出的 @ 或斜杠建議清單，保留草稿不清空。
  void _dismissFloatingMenu() {
    final mention = _mentioning;
    if (mention != null) {
      setState(() => _dismissed = mention.start);
      WidgetsBinding.instance.addPostFrameCallback((_) => _syncMenu());
      return;
    }
    if (_suggestions.isNotEmpty) {
      final normalized = committedText(widget.controller.value).replaceAll('\u2006', '');
      setState(() => _slashDismissed = normalized);
      WidgetsBinding.instance.addPostFrameCallback((_) => _syncMenu());
    }
  }

  /// 游標前面正在打的 @ 引用（網頁端 Composer.tsx 的 mentioning）：跟斜杠建議一樣，能輸入、輸入框有焦點時才算。
  Mention? get _mentioning {
    final hasCustom = widget.mentionItems != null;
    final hasFiles = widget.mention != null && hasTranscript(widget.agent);
    if ((!hasCustom && !hasFiles) || !widget.canInput || !widget.focusNode.hasFocus) return null;
    final value = widget.controller.value;
    final caret = value.selection.isValid ? value.selection.extentOffset : value.text.length;
    final typed = mentionAt(value.text, caret);
    if (typed == null || typed.start == _dismissed) return null;
    // 游標緊接在小膠囊後面時，前面的 @ 是上傳引用的開頭，不是在打 @ 引用。
    if (pillsOf(value.text).any((pill) => pill.from == typed.start)) return null;
    return typed;
  }

  /// 上一次列出的檔案（打的字、檔案清單、改過的檔案都沒變時沿用，不必每一格都在整個專案裡搜尋）。
  ({String query, List<String>? files, List<String> changed, List<String> list})? _mentionCache;

  /// 要列出的檔案（logic/mention.dart 的 mentionMatches）；檔案清單還沒讀到時先列改過的檔案。
  List<String> _mentionList(Mention mention) {
    final source = widget.mention!;
    final cache = _mentionCache;
    if (cache != null &&
        cache.query == mention.query &&
        identical(cache.files, source.files) &&
        identical(cache.changed, source.changed)) {
      return cache.list;
    }
    final list = mentionMatches(source.files ?? const [], source.changed, mention.query);
    _mentionCache = (query: mention.query, files: source.files, changed: source.changed, list: list);
    return list;
  }

  /// 選了一個檔案：「@打的字」換成「@路徑 」，游標放在空白後面，焦點留在輸入框。
  void _pickMention(Mention mention, String path) {
    final next = insertMention(widget.controller.text, mention, path);
    widget.controller.value = TextEditingValue(
      text: next.text,
      selection: TextSelection.collapsed(offset: next.caret),
    );
    widget.focusNode.requestFocus();
  }

  /// 選了建議的命令：會打開 CLI 畫面或只印出結果的直接送出；其他的放進輸入框，後面一個空白，接著補參數。
  void _accept(SlashCommand item) {
    if (pickCommand(item, canInput: widget.canInput) == CommandPick.run && widget.onRunCommand != null) {
      widget.controller.clear();
      widget.onRunCommand!(item);
      return;
    }
    final text = insertedCommand(item);
    widget.controller.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    widget.focusNode.requestFocus();
  }

  void _scrollMentionIntoView(int index, {required bool forward}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final ctx = _mentionRowKeys[index]?.currentContext;
      if (ctx == null || Scrollable.maybeOf(ctx) == null) return;
      Scrollable.ensureVisible(
        ctx,
        duration: const Duration(milliseconds: 120),
        curve: Curves.easeOut,
        alignmentPolicy: forward
            ? ScrollPositionAlignmentPolicy.keepVisibleAtEnd
            : ScrollPositionAlignmentPolicy.keepVisibleAtStart,
      );
    });
  }

  /// 清單開著時的按鍵（輸入法正在組字時不攔）。@ 引用：上下選、Tab 或 Enter 放進去、Esc 收起（字留著）。斜杠建議：
  /// 上下選、Tab 或 Enter 接受、Esc 清掉草稿。
  KeyEventResult _menuKey(FocusNode node, KeyEvent event) {
    final composing = _field.value.composing;
    if (event is KeyUpEvent || (composing.isValid && !composing.isCollapsed)) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final keyboard = HardwareKeyboard.instance;
    // ⌘. / Ctrl+.：忙碌時直接中斷當前回合。
    if (widget.busy &&
        widget.canInput &&
        event is KeyDownEvent &&
        key == LogicalKeyboardKey.period &&
        (keyboard.isMetaPressed || keyboard.isControlPressed) &&
        !keyboard.isShiftPressed &&
        !keyboard.isAltPressed) {
      widget.onInterrupt();
      return KeyEventResult.handled;
    }
    // ⌘／Ctrl＋Shift＋回車：把草稿派給新的會話做（網頁端 Composer.tsx 的 keyDown 最先看這一個）。
    final dispatch = widget.onDispatch;
    if (dispatch != null &&
        event is KeyDownEvent &&
        (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) &&
        keyboard.isShiftPressed &&
        (keyboard.isMetaPressed || keyboard.isControlPressed)) {
      dispatch();
      return KeyEventResult.handled;
    }
    // Alt+Enter：工作中且有草稿時直接插隊送入當前回合。
    if (_queueing &&
        _draft.trim().isNotEmpty &&
        widget.canInput &&
        !_sending &&
        widget.onSteer != null &&
        event is KeyDownEvent &&
        (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) &&
        keyboard.isAltPressed &&
        !keyboard.isMetaPressed &&
        !keyboard.isControlPressed &&
        !keyboard.isShiftPressed) {
      _steer();
      return KeyEventResult.handled;
    }
    // 露出小終端、輸入框是空的：方向鍵、回車、Esc、Tab 轉給 CLI（按著修飾鍵的不算）。
    final pass = widget.onPassKey;
    if (pass != null &&
        !_sending &&
        widget.controller.text.isEmpty &&
        !keyboard.isShiftPressed &&
        !keyboard.isAltPressed &&
        !keyboard.isControlPressed &&
        !keyboard.isMetaPressed) {
      final id = _passKeys[key];
      if (id != null) {
        pass(id);
        return KeyEventResult.handled;
      }
    }
    final enter =
        (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) && !keyboard.isShiftPressed;
    final mention = _mentioning;
    final customMentions = mention != null && widget.mentionItems != null
        ? widget.mentionItems!(mention.query)
        : const <ComposerMentionItem>[];
    final files = mention != null && widget.mentionItems == null ? _mentionList(mention) : const <String>[];
    final mentionCount = widget.mentionItems != null ? customMentions.length : files.length;
    if (mention != null && mentionCount > 0) {
      if (key == LogicalKeyboardKey.arrowDown || key == LogicalKeyboardKey.arrowUp) {
        final forward = key == LogicalKeyboardKey.arrowDown;
        final next = (_picked + (forward ? 1 : -1) + mentionCount) % mentionCount;
        setState(() => _picked = next);
        _scrollMentionIntoView(next, forward: forward);
        return KeyEventResult.handled;
      }
      if (event is KeyDownEvent && (key == LogicalKeyboardKey.tab || enter)) {
        final index = math.min(_picked, mentionCount - 1);
        final target = widget.mentionItems != null ? customMentions[index].insert : files[index];
        _pickMention(mention, target);
        return KeyEventResult.handled;
      }
      if (event is KeyDownEvent && key == LogicalKeyboardKey.escape) {
        setState(() => _dismissed = mention.start);
        WidgetsBinding.instance.addPostFrameCallback((_) => _syncMenu());
        return KeyEventResult.handled;
      }
    }
    // 在改排隊的訊息：Esc 取消修改（網頁端照 @ 清單之後、送出之前的順序看；保存送出途中不取消）。
    if (_editing &&
        !_sending &&
        event is KeyDownEvent &&
        key == LogicalKeyboardKey.escape &&
        widget.onCancelEdit != null) {
      widget.onCancelEdit!();
      return KeyEventResult.handled;
    }
    final list = _suggestions;
    // 沒有清單時上下鍵可以取回送過的訊息（網頁端照斜杠建議、Esc 取消修改之後的順序看）。
    if (list.isEmpty) return _historyKey(event) ?? _enterKey(event);
    if (key == LogicalKeyboardKey.arrowDown || key == LogicalKeyboardKey.arrowUp) {
      final delta = key == LogicalKeyboardKey.arrowDown ? 1 : -1;
      setState(() => _selected = (_selected + delta + list.length) % list.length);
      return KeyEventResult.handled;
    }
    if (event is KeyDownEvent && (key == LogicalKeyboardKey.tab || enter)) {
      _accept(list[_selected.clamp(0, list.length - 1)]);
      return KeyEventResult.handled;
    }
    if (event is KeyDownEvent && key == LogicalKeyboardKey.escape) {
      widget.controller.clear();
      return KeyEventResult.handled;
    }
    return _enterKey(event);
  }

  /// 上下鍵取回送過的訊息（網頁端 composer.ts 的 historyKey）：游標在最前面按 ↑ 換成上一則，在最後面按 ↓ 換成下一則、
  /// 最後還原草稿；按著 Alt、⌘、Ctrl 的不算。組字中的按鍵在 [_menuKey] 開頭已放過。
  KeyEventResult? _historyKey(KeyEvent event) {
    final history = widget.history;
    final key = event.logicalKey;
    if (history == null || (key != LogicalKeyboardKey.arrowUp && key != LogicalKeyboardKey.arrowDown)) return null;
    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isAltPressed || keyboard.isMetaPressed || keyboard.isControlPressed) return null;
    final value = _field.value;
    final selection = value.selection;
    if (!selection.isValid) return null;
    final ({HistoryState state, String text})? next;
    if (key == LogicalKeyboardKey.arrowUp) {
      if (selection.start != 0 || selection.end != 0) return null;
      next = step(history.value, -1, _draft);
    } else {
      if (selection.start != value.text.length || selection.end != value.text.length) return null;
      next = step(history.value, 1, _draft);
    }
    if (next == null) return null;
    history.value = next.state;
    widget.controller.value = TextEditingValue(
      text: next.text,
      selection: TextSelection.collapsed(offset: next.text.length),
    );
    return KeyEventResult.handled;
  }

  /// 設定的「回车发送」（網頁端的 prefs.enterSends；沒設過時滑鼠操作是、觸控不是）。
  bool get _enterSends => ViewPrefs.of(context).enterSends;

  /// 螢幕鍵盤的換行鍵寫成「发送」、按了直接送出（網頁端的 enterKeyHint='send'；iOS 的 Safari 按了送出 Enter 的 keydown）。
  /// 網頁版照舊是換行鍵：瀏覽器的 Enter 會經 [_enterKey] 送出，再交給輸入法的動作就送了兩次。
  bool get _sendKey => !kIsWeb && UiScale.touchOf(context) && _enterSends;

  /// 實體鍵盤的回車（網頁端 composer.ts 的 composerKey）：⌘／Ctrl+回車一律送出，Shift／Alt+回車換行，單按照設定的
  /// 「回车发送」。組字中的回車在 [_menuKey] 開頭就放過了。
  KeyEventResult _enterKey(KeyEvent event) {
    final key = event.logicalKey;
    if (key != LogicalKeyboardKey.enter && key != LogicalKeyboardKey.numpadEnter) return KeyEventResult.ignored;
    final keyboard = HardwareKeyboard.instance;
    final action = composerKey(
      KeyLike(
        key: 'Enter',
        shiftKey: keyboard.isShiftPressed,
        metaKey: keyboard.isMetaPressed,
        ctrlKey: keyboard.isControlPressed,
        altKey: keyboard.isAltPressed,
      ),
      _enterSends,
    );
    switch (action) {
      case ComposerAction.send:
        // 按住不放的重複不再送。
        if (event is KeyDownEvent) _send();
        return KeyEventResult.handled;
      case ComposerAction.newline:
        // 輸入框的動作是換行時交給它自己換行；是「发送」時（[_sendKey]）自己插入，不然會被當成送出。
        if (!_sendKey) return KeyEventResult.ignored;
        _newline();
        return KeyEventResult.handled;
      case ComposerAction.none:
        return KeyEventResult.ignored;
    }
  }

  /// 在游標處換行（蓋掉選取的字）。
  void _newline() {
    final value = _field.value;
    final range = value.selection.isValid ? value.selection : TextSelection.collapsed(offset: value.text.length);
    _field.value = TextEditingValue(
      text: value.text.replaceRange(range.start, range.end, '\n'),
      selection: TextSelection.collapsed(offset: range.start + 1),
    );
  }

  /// 螢幕鍵盤按了「发送」：露出小終端、輸入框是空的時候當成回車轉給 CLI（跟換行鍵那一條路一樣，見 [_KeyFormatter]），
  /// 其餘照送出鍵。
  void _submitted() {
    final pass = widget.onPassKey;
    if (pass != null && !_sending && _draft.isEmpty) {
      pass(KeyId.enter);
    } else {
      _send();
    }
  }

  /// 浮在輸入卡上方的清單（`.slash-menu`，@ 引用另加 `.mention-menu`）：按 [FloatHost] 剩餘頂部可視高度裁切，
  /// 不頂出劉海／靈動島；包 [ImeCommitSkip] 防止點擊候選列時被 [ImeCommit] 搶改草稿。
  Widget _floatingMenu(BuildContext context, double width) {
    final c = TapTheme.colorsOf(context);
    final theme = TapTheme.of(context);
    // 網頁端的固定 CSS 像素：電腦上乘 desktopPx（整個畫面放大過）。
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final mention = _suggestions.isEmpty ? _mentioning : null;
    final rise = CurvedAnimation(parent: _rise, curve: tapEase);
    final topInset = FloatHost.verticalInsetsOf(context).top;
    final screenCap = math.min(16 * 13.0, MediaQuery.sizeOf(context).height * 0.4);
    var availableAbove = screenCap;
    final box = _cardKey.currentContext?.findRenderObject();
    if (box is RenderBox && box.attached && box.hasSize) {
      final top = box.localToGlobal(Offset.zero).dy;
      availableAbove = math.max(48.0, top - topInset - 12 * px);
    }
    final menuMaxHeight = math.min(screenCap, availableAbove);
    return CompositedTransformFollower(
      link: _link,
      targetAnchor: Alignment.topLeft,
      followerAnchor: Alignment.bottomLeft,
      offset: Offset(px, -5 * px),
      child: Align(
        alignment: Alignment.bottomLeft,
        child: TextFieldTapRegion(
          child: ImeCommitSkip(
            child: AnimatedBuilder(
              animation: rise,
              builder: (context, child) => Opacity(
                opacity: rise.value,
                child: Transform.translate(offset: Offset(0, 6 * (1 - rise.value)), child: child),
              ),
              child: Semantics(
                container: true,
                explicitChildNodes: true,
                child: Container(
                  width: math.max(0.0, width - 2 * px),
                  constraints: BoxConstraints(maxHeight: menuMaxHeight),
                  padding: EdgeInsets.all(4 * px),
                  decoration: BoxDecoration(
                    color: c.panelBg,
                    border: Border.all(color: c.border, width: px),
                    borderRadius: BorderRadius.circular(TapSizes.radiusLg * px),
                    boxShadow: theme.shadows.shadowOverlay,
                  ).withInset(theme.shadows.overlayInset),
                  child: SingleChildScrollView(
                    child: mention == null
                        ? SlashSuggestionRows(commands: _suggestions, picked: _selected, px: px, onPick: _accept)
                        : Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: widget.mentionItems != null
                                ? _customMentionRows(context, c, px, mention)
                                : _mentionRows(context, c, px, mention),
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

  GlobalKey _mentionKeyFor(int index) => _mentionRowKeys.putIfAbsent(index, GlobalKey.new);

  /// 清單的一列（`.slash-menu button`）：至少一個觸控高（--hit），留白 6 10，選中的暖品牌淡底。
  Widget _menuRow(
    BuildContext context,
    TapColors c,
    double px, {
    Key? key,
    required String label,
    required bool selected,
    required VoidCallback onTap,
    required Widget child,
  }) {
    final dark = TapTheme.of(context).dark;
    return Semantics(
      key: key,
      button: true,
      selected: selected,
      label: label,
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          constraints: BoxConstraints(minHeight: hitOf(context)),
          padding: EdgeInsets.symmetric(horizontal: 10 * px, vertical: 6 * px),
          decoration: BoxDecoration(
            color: selected ? mix(c.brand, dark ? 0.18 : 0.10, c.panelBg, space: MixSpace.oklab) : null,
            borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * px),
          ),
          child: child,
        ),
      ),
    );
  }

  /// 自訂 @ 浮出清單（例如團隊成員）：外框、選中高亮與高度同專案檔案清單。
  List<Widget> _customMentionRows(BuildContext context, TapColors c, double px, Mention mention) {
    final items = widget.mentionItems!(mention.query);
    final picked = math.min(_picked, math.max(0, items.length - 1));
    return [
      for (final (index, item) in items.indexed)
        _menuRow(
          context,
          c,
          px,
          key: _mentionKeyFor(index),
          label: item.label,
          selected: index == picked,
          onTap: () => _pickMention(mention, item.insert),
          child: Row(
            spacing: 8 * px,
            children: [
              ?item.leading,
              Expanded(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 6 * px,
                  children: [
                    Flexible(
                      child: Text(
                        item.title,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(12.2, height: 18, weight: FontWeight.w600, color: c.fg),
                      ),
                    ),
                    ?item.afterTitle,
                  ],
                ),
              ),
              if (item.hint case final hint? when hint.isNotEmpty)
                Text(hint, maxLines: 1, softWrap: false, style: TapText.sans(11.0, height: 16, color: c.mutedFg)),
            ],
          ),
        ),
    ];
  }

  /// @ 引用的清單（`.mention-menu`）：一行一個檔案，檔名在前（品牌色，不縮），所在的資料夾跟在後面（等寬、淡一點，太長的
  /// 在後面省略）；檔案清單還在讀時最後一列寫「正在读取项目的文件…」。
  List<Widget> _mentionRows(BuildContext context, TapColors c, double px, Mention mention) {
    final files = _mentionList(mention);
    final picked = math.min(_picked, math.max(0, files.length - 1));
    return [
      for (final (index, path) in files.indexed)
        Builder(
          key: _mentionKeyFor(index),
          builder: (context) {
            final slash = path.lastIndexOf('/');
            final name = path.substring(slash + 1);
            final folder = slash > 0 ? path.substring(0, slash) : '';
            return _menuRow(
              context,
              c,
              px,
              label: folder.isEmpty ? name : '$name $folder',
              selected: index == picked,
              onTap: () => _pickMention(mention, path),
              child: LayoutBuilder(
                builder: (context, box) => Row(
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  children: [
                    // 檔名不縮（很長時最多一整列寬，免得撐破）；資料夾拿剩下的寬，放不下就省略。
                    ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: box.maxWidth),
                      child: Text(
                        name,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.mono(12.0714, height: 18, color: c.brand),
                      ),
                    ),
                    if (folder.isNotEmpty)
                      Flexible(
                        child: Padding(
                          padding: EdgeInsets.only(left: 12 * px),
                          child: Text(
                            folder,
                            maxLines: 1,
                            softWrap: false,
                            overflow: TextOverflow.ellipsis,
                            style: TapText.mono(10.6786, height: 16, color: c.mutedFg),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            );
          },
        ),
      if (widget.mention?.files == null)
        Semantics(
          liveRegion: true,
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: 10 * px, vertical: 6 * px),
            child: Row(
              spacing: 6 * px,
              children: [
                Spinner(size: 13 * px, color: c.mutedFg),
                Flexible(
                  child: Text('正在读取项目的文件…', style: TapText.sans(11.6071, height: 17.4, color: c.mutedFg)),
                ),
              ],
            ),
          ),
        ),
    ];
  }

  String get _draft => widget.controller.text;

  bool get _editing => widget.editing != null;

  bool get _queueing => !_editing && widget.working && widget.onQueue != null && tracksState(widget.agent);

  bool get _directCommand => knownSlashCommand(widget.commands, _draft);

  Future<void> _deliver(_Action action) async {
    if (_draft.trim().isEmpty || !widget.canInput || _sending) return;
    final onSend = widget.onSend;
    final onQueue = widget.onQueue;
    final onSteer = widget.onSteer;
    final onSaveEdit = widget.onSaveEdit;
    final onAfterSend = widget.onAfterSend;
    final onSendStarted = widget.onSendStarted;
    final onSendSettled = widget.onSendSettled;
    if (action == _Action.queue && onQueue == null) return;
    if (action == _Action.steer && onSteer == null) return;
    if (action == _Action.save && onSaveEdit == null) return;

    final controller = widget.controller;
    final original = controller.text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    final addons = widget.onBeforeSend?.call(original) ?? widget.addons;
    var started = false;
    var done = false;
    try {
      for (final addon in addons) {
        addon.snapshotForSend();
      }
      setState(() {
        _confirm = null;
        _sending = true;
      });
      // 在清空輸入框前一刻才通知宿主保護草稿存檔，並納入 try/finally，避免前置步驟拋錯導致宿主殘留待送狀態。
      onSendStarted?.call(original);
      started = true;
      // 按下送出後立即清空輸入框（下一幀即清掉文字、小膠囊與插件預覽），不再等網路來回；
      // 送出期間若使用者輸入新字不會被清掉，失敗或插件取消時再將原文放回並保留輸入法組字範圍。
      controller.clear();
      // 插件先處理要送的文字（例如發送前自動轉換）；有插件說不送（null）就不送出，原文會放回輸入框。
      // 上傳引用前後先補上空白（小膠囊可以緊貼著字），CLI 才認得出檔案。
      final message = action == _Action.send || action == _Action.steer
          ? normalizeSlashCommand(widget.commands, original)
          : original;
      final text = await prepareSendWith(addons, spacedRefs(message));
      if (text != null && text.trim().isNotEmpty) {
        done = switch (action) {
          _Action.queue => await onQueue!(text),
          _Action.steer => await onSteer!(text),
          _Action.save => await onSaveEdit!(text),
          _ => await onSend(text, action == _Action.send),
        };
      }
    } catch (error) {
      debugPrint('发送消息时出错：$error');
      done = false;
    } finally {
      // 優先由擁有控制器與存檔的宿主收尾（即使輸入卡在送出途中被卸載也能放回原文或寫回存檔）；
      // 未提供宿主收尾回呼時，由輸入卡在仍掛載時放回並保留進行中的組字與游標位置。
      if (started) {
        if (onSendSettled != null) {
          onSendSettled(original, done);
        } else if (!done && mounted && identical(widget.controller, controller)) {
          controller.value = prependDraftValue(controller.value, original);
        }
      }
      for (final addon in addons) {
        addon.finishSend(sent: done);
      }
      onAfterSend?.call();
      if (mounted) setState(() => _sending = false);
    }
  }

  bool get _canOfflineStash => widget.offlineStashable && !widget.canInput && widget.onOfflineStash != null;

  void _stashOffline() {
    final text = _draft.trim();
    if (text.isEmpty || !_canOfflineStash || _sending) return;
    widget.onOfflineStash!(text);
    widget.controller.clear();
  }

  // CLI 剛提醒過還沒回應時，回車可能直接選中權限選項，先讓使用者確認。排隊不會馬上打字進 CLI，不必確認。
  void _send() {
    if (_draft.trim().isEmpty || _sending) return;
    if (_canOfflineStash) {
      _stashOffline();
      return;
    }
    if (!widget.canInput) return;
    if (_editing) {
      _deliver(_Action.save);
    } else if (_queueing && !_directCommand) {
      _deliver(_Action.queue);
    } else if (widget.pending) {
      setState(() => _confirm = _Action.send);
    } else {
      _deliver(_Action.send);
    }
  }

  void _steer() {
    if (_draft.trim().isEmpty || !widget.canInput || _sending) return;
    if (widget.pending) {
      setState(() => _confirm = _Action.steer);
    } else {
      _deliver(_Action.steer);
    }
  }

  void _onDraftOverflow(String overflowText) {
    final now = DateTime.now();
    if (_lastOverflowAt != null && now.difference(_lastOverflowAt!) < const Duration(seconds: 1)) return;
    _lastOverflowAt = now;
    final upload = widget.onPasteFiles;
    showToast(
      context,
      '内容超过 5 万字上限，已拦截',
      note: upload != null ? '可转为文本附件发送，完整保留内容' : '请精简后分次发送',
      duration: const Duration(seconds: 6),
      close: '关闭提示',
      action: upload != null && overflowText.isNotEmpty
          ? (
              label: '转为文本附件',
              run: () {
                if (!mounted || !widget.canInput) return;
                upload([
                  PastedFile(
                    name: 'pasted-text.txt',
                    type: 'text/plain',
                    bytes: Uint8List.fromList(utf8.encode(overflowText)),
                  ),
                ]);
              },
            )
          : null,
    );
  }

  void _insertAt() {
    final value = _field.value;
    final range = value.selection.isValid ? value.selection : TextSelection.collapsed(offset: value.text.length);
    final before = value.text.substring(0, range.start);
    final needSpace = before.isNotEmpty && !RegExp(r'\s$').hasMatch(before);
    final insert = needSpace ? ' @' : '@';
    _field.value = TextEditingValue(
      text: value.text.replaceRange(range.start, range.end, insert),
      selection: TextSelection.collapsed(offset: range.start + insert.length),
    );
    widget.focusNode.requestFocus();
  }

  void _openCommandSheet() {
    if (widget.commands.isEmpty) return;
    unawaited(
      showCommandSheet(
        context,
        commands: widget.commands,
        onPick: (item) {
          if (widget.onPickCommand != null) {
            widget.onPickCommand!(item);
          } else {
            _accept(item);
          }
        },
      ),
    );
  }

  void _openHistorySheet() {
    final history = widget.history;
    if (history == null) return;
    unawaited(
      showComposerHistorySheet(context, history: history, controller: widget.controller, focusNode: widget.focusNode),
    );
  }

  Future<void> _pasteFromBar() async {
    if (!kIsWeb && widget.onPasteFiles != null && widget.canInput) {
      final clip = await PasteFiles.read();
      if (!mounted) return;
      final files = clip == null ? const <PastedFile>[] : PasteFiles.filesToUpload(clip);
      if (files.isNotEmpty) {
        _pasted(files);
        return;
      }
    }
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final rawText = data?.text;
    if (!mounted || rawText == null || rawText.isEmpty) return;
    final text = rawText.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    final current = _field.value;
    final range = current.selection.isValid ? current.selection : TextSelection.collapsed(offset: current.text.length);
    final nextDecoded = _codes.decode(current.text.replaceRange(range.start, range.end, text));
    if (nextDecoded.length > 50000) {
      _onDraftOverflow(text);
      return;
    }
    final encoded = _codes.encode(text);
    _field.value = TextEditingValue(
      text: current.text.replaceRange(range.start, range.end, encoded),
      selection: TextSelection.collapsed(offset: range.start + encoded.length),
    );
    widget.focusNode.requestFocus();
  }

  void _openFullscreenDraft() {
    unawaited(
      showFullscreenDraftSheet(
        context,
        controller: widget.controller,
        placeholder: _placeholder,
        focusNode: widget.focusNode,
        pillImage: _thumb,
        onSend: (widget.canInput || _canOfflineStash) && !_sending ? _send : null,
        sendLabel: _canOfflineStash
            ? '暂存待发'
            : _editing
            ? '保存'
            : _queueing && !_directCommand
            ? '加入队列'
            : '发送',
      ),
    );
  }

  List<KeyboardBarAction> _keyboardBarActions(BuildContext context) {
    final hasSlash = widget.commands.isNotEmpty;
    final hasMention = widget.mentionItems != null || (widget.mention != null && hasTranscript(widget.agent));
    final hasHistoryObj = widget.history != null;
    final hasHistoryEntries = hasHistoryObj && widget.history!.value.entries.isNotEmpty;
    final enterSends = _enterSends;
    final canPaste = widget.canInput || _canOfflineStash;
    final key = (
      slash: hasSlash,
      mention: hasMention,
      history: hasHistoryObj,
      hasHistory: hasHistoryEntries,
      enterSends: enterSends,
      canPaste: canPaste,
    );
    if (_barKey == key) return _barActions;
    _barKey = key;
    _barActions = [
      if (hasSlash) KeyboardBarAction(id: 'slash', label: '斜杠命令', shortLabel: '/', onTap: _openCommandSheet),
      if (hasMention) KeyboardBarAction(id: 'mention', label: '引用文件', shortLabel: '@', onTap: _insertAt),
      if (hasHistoryObj)
        KeyboardBarAction(
          id: 'history',
          label: '历史提示',
          shortLabel: '历史',
          icon: TapIcon.history,
          enabled: hasHistoryEntries,
          onTap: _openHistorySheet,
        ),
      KeyboardBarAction(
        id: 'paste',
        label: '粘贴',
        shortLabel: '粘贴',
        icon: TapIcon.clipboardPaste,
        enabled: canPaste,
        onTap: () => unawaited(_pasteFromBar()),
      ),
      KeyboardBarAction(
        id: 'fullscreen',
        label: '全屏编辑',
        shortLabel: '全屏',
        icon: TapIcon.maximize2,
        onTap: _openFullscreenDraft,
      ),
      if (enterSends)
        KeyboardBarAction(id: 'newline', label: '换行', shortLabel: '换行', icon: TapIcon.cornerDownLeft, onTap: _newline),
    ];
    return _barActions;
  }

  String get _placeholder {
    if (_canOfflineStash) return '连接已断开，输入内容可暂存并在重连后自动发送…';
    if (!widget.canInput) return widget.blocked;
    if (_editing) return '修改这条排队的消息…';
    // 提示不寫 CLI 的名稱（網頁端：Safari 會把帶「Code」的欄位當成驗證碼欄位）。
    final text =
        widget.placeholder ??
        (isShell(widget.agent)
            ? '输入命令…'
            : terminalLike(widget.agent)
            ? '输入要发送的内容…'
            : _queueing
            ? (widget.pending ? '在等你选择，发送会排队…' : '工作中，发送会排队…')
            : '下一步要做什么…');
    // 電腦版寫出怎麼送出（「（回车发送 · Shift+回车换行）」），手機版不寫（網頁端 SessionView.tsx 傳給輸入卡的 hint）。
    if (UiScale.mobileOf(context)) return text;
    return text +
        composerHint(
          sendHint(enterSends: _enterSends, mac: ViewPrefs.mac),
          queueing: _queueing,
        );
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final shadows = TapTheme.of(context).shadows;
    final focused = widget.focusNode.hasFocus;
    final draft = _draft;
    final empty = draft.trim().isEmpty;
    final queueing = _queueing;
    final mobile = UiScale.mobileOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    // 送出鍵變成中斷：CLI 在工作且輸入框空著；有草稿時仍在右側保留獨立緊湊紅色停止圓鈕。
    final showStop = widget.busy && !_editing;
    final stopOnly = showStop && empty && !_sending;
    final insets = FloatHost.verticalInsetsOf(context);
    final viewportHeight = MediaQuery.sizeOf(context).height;
    final availHeight = math.max(0.0, viewportHeight - insets.top - insets.bottom);
    final maxHeight = mobile
        ? math.max(36.0, math.min(168.0, availHeight * 0.28))
        : (viewportHeight * 0.32).clamp(64.0, 168.0);
    final textStyle = TapText.sans(13, height: 20.15, color: c.fg);
    // 輸入框裡的小膠囊：每次重畫都換上（縮圖讀到了、選取蓋到了要跟著變）。
    final onPill = widget.onPill;
    final pills = mobile ? pillsOf(draft) : const <Pill>[];
    _field.pillBuilder = (pill, index, selected) => ComposerPill(
      pill: pill,
      selected: selected,
      image: pill.image ? _thumb(pill.path) : null,
      onOpen: onPill == null ? null : (rect) => onPill(pill, rect),
    );
    // 輸入權在另一台時整張卡變灰（styles.css 的 .composer.is-blocked:focus-within 換成一般的邊框）。
    // 運行中保持沉穩中性 borderStrong（自訂 --composer-border 的主題沿用其值），僅輸入框鍵盤聚焦時輕顯品牌色邊框與淡光暈。
    final ring = focused && (widget.canInput || _canOfflineStash);
    final dark = TapTheme.of(context).dark;
    final baseBorder = c.composerBorder == c.border ? c.borderStrong : c.composerBorder;
    final border = ring ? mix(c.brand, dark ? 0.50 : 0.45, baseBorder, space: MixSpace.oklab) : baseBorder;
    // 剛從另一台切過來：邊框從紫色淡回來，貼著的紫光往外擴到 12 淡掉（`composer-arrive`）。
    final arriving = _arrive.isAnimating;
    final t = tapEase.transform(_arrive.value);
    final radius = widget.flatTop
        ? BorderRadius.vertical(bottom: Radius.circular(mobile ? TapSizes.radiusLg * 14 / 12 : TapSizes.radiusXl * px))
        : BorderRadius.circular(mobile ? TapSizes.radiusLg * 14 / 12 : TapSizes.radiusXl * px);
    final coreBorder = Border.all(color: arriving ? Color.lerp(c.brand, border, t)! : border);
    final coreShadows = [
      if (arriving)
        BoxShadow(
          color: c.brand.withValues(alpha: 0.45 * (1 - t)),
          spreadRadius: 12 * t,
        ),
      if (ring && !arriving) BoxShadow(color: c.brand.withValues(alpha: 0.12), spreadRadius: 3),
      ...(arriving ? shadows.shadowFloat : shadows.composerShadow),
    ];
    final coreInset = arriving ? shadows.floatInset : shadows.composerInset;
    // 主題的掛勾樣式（`[data-part="composer"]`，聚焦、不能輸入的狀態）：框、圓角、陰影照它；剛從另一台切過來的那一下照核心的
    // 動畫（網頁端是 CSS 動畫，蓋過一般的規則）。光圈照同一個圓角。
    Widget card(PartStyle part) => AnimatedContainer(
      duration: arriving ? Duration.zero : TapMotion.normal,
      // 底照 --composer-bg（主題包可以是漸層、圖檔或半透明，見 ui/theme_surface.dart）。
      decoration: PartSurface(
        arriving ? PartStyle.none : part,
        paint: ThemePaints.of(context).composer,
        color: c.composerBg,
        radius: radius,
        border: coreBorder,
        shadows: coreShadows,
        inset: coreInset,
        current: c.fg,
        scale: px,
      ).decoration(context),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ?widget.aside,
          if (_editing) _editingNote(c),
          if (_confirm != null && widget.pending) _confirmCard(c),
          if (mobile && pills.isNotEmpty)
            ComposerAttachmentBar(
              pills: pills,
              thumbOf: _thumb,
              onTap: (pill, rect) {
                if (pill.image && widget.onAnnotatePill != null) {
                  widget.onAnnotatePill!(pill);
                } else {
                  widget.onPill?.call(pill, rect);
                }
              },
              onRemove: (pill) {
                final next = withoutRange(widget.controller.text, pill.from, pill.to);
                widget.controller.value = TextEditingValue(
                  text: next,
                  selection: TextSelection.collapsed(offset: math.min(pill.from, next.length)),
                );
              },
            ),
          // 點輸入卡的空白處也能打字（輸入框本身只有字那麼高）。手指按在這裡時告訴網頁版的頁面診斷（長按輸入框的字）。
          Listener(
            onPointerDown: (event) {
              if (event.kind == PointerDeviceKind.touch) PageTrace.instance.composerPressed();
            },
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: widget.focusNode.requestFocus,
              child: ConstrainedBox(
                constraints: BoxConstraints(minHeight: mobile ? 33.43 : 44 * px, maxHeight: maxHeight),
                child: Semantics(
                  label: widget.inputLabel,
                  textField: true,
                  child: Focus(
                    canRequestFocus: false,
                    skipTraversal: true,
                    onKeyEvent: _menuKey,
                    // ⌘／Ctrl＋C、X（與 macOS 選單列的拷貝、剪下）：拷出草稿裡的字（輸入框的這兩個動作可以由外層換掉）。
                    // ⌘／Ctrl＋V：剪貼簿裡有截圖或檔案時上傳（_PasteAction）。
                    child: Actions(
                      actions: {
                        CopySelectionTextIntent: CallbackAction<CopySelectionTextIntent>(
                          onInvoke: (intent) {
                            _copy(cut: intent.collapseSelection);
                            return null;
                          },
                        ),
                        PasteTextIntent: PasteFilesAction(
                          canPaste: () => widget.canInput,
                          onPasteFiles: widget.onPasteFiles == null ? null : _pasted,
                          isMounted: () => mounted,
                        ),
                      },
                      child: CupertinoTextField(
                        cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                        controller: _field,
                        focusNode: widget.focusNode,
                        decoration: null,
                        padding: mobile
                            ? const EdgeInsets.fromLTRB(12, 9, 12, 2)
                            : EdgeInsets.fromLTRB(14 * px, 12 * px, 14 * px, 4 * px),
                        // 電腦版的輸入框至少 44 高、比一行字高：字從上面排起，不上下置中。
                        textAlignVertical: mobile ? null : TextAlignVertical.top,
                        style: textStyle,
                        placeholder: _placeholder,
                        placeholderStyle: textStyle.copyWith(color: c.mutedFg),
                        cursorColor: c.brand,
                        minLines: 1,
                        maxLines: null,
                        keyboardType: TextInputType.multiline,
                        textInputAction: _sendKey ? TextInputAction.send : TextInputAction.newline,
                        // 按了「发送」不收起鍵盤（預設會讓輸入框失去焦點）。
                        onEditingComplete: _sendKey ? () {} : null,
                        onSubmitted: _sendKey ? (_) => _submitted() : null,
                        inputFormatters: [
                          _KeyFormatter(this),
                          PillBackspaceGuard(_codes),
                          PillTextFormatter(_codes),
                          DraftLimitFormatter(_codes, 50000, onOverflow: _onDraftOverflow),
                        ],
                        contextMenuBuilder: _contextMenu,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          // 插件的位置：輸入框下方（例如繁體轉換的同步預覽）。
          for (final addon in widget.addons) ?addon.preview(context),
          Padding(
            padding: mobile
                ? const EdgeInsets.fromLTRB(6, 0, 6, 6)
                : EdgeInsets.fromLTRB(8 * px, 2 * px, 8 * px, 8 * px),
            child: SplitRow(
              keepStartWidth: mobile && widget.lead != null,
              start: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (widget.showAdd)
                    widget.add ??
                        ToolButton(icon: TapIcon.plus, label: '更多输入方式', onTap: widget.canInput ? widget.onAdd : null),
                  // 「直接键入」：鍵盤圖示 16；手機版只有圖示，其他時候後面寫字（`.composer-tools` 的間距 2）。
                  if (widget.onDirect case final onDirect? when terminalLike(widget.agent)) ...[
                    if (widget.showAdd) SizedBox(width: 2 * px),
                    ToolButton(
                      icon: TapIcon.keyboard,
                      label: '直接键入',
                      text: '直接键入',
                      size: 16,
                      onTap: widget.canInput ? onDirect : null,
                    ),
                  ],
                  if (widget.lead != null) ...[
                    if (widget.showAdd || (widget.onDirect != null && terminalLike(widget.agent)))
                      const SizedBox(width: 2),
                    Flexible(child: widget.lead!),
                  ],
                ],
              ),
              end: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (widget.trail != null) ...[
                    Flexible(child: _ZeroMinWidth(child: widget.trail!)),
                    const SizedBox(width: 2),
                  ],
                  // 插件的位置：送出鍵左邊的工具鍵（例如「转为繁体」）。
                  for (final addon in widget.addons)
                    if (!widget.addonsInMenu || addon.menuPluginId == null)
                      if (addon.action(context) case final action?) ...[action, const SizedBox(width: 2)],
                  // 空草稿不放灰掉占位「插队」；有草稿且可插隊時才顯示。
                  if (queueing && !empty && widget.onSteer != null) ...[
                    _RoundButton(
                      label: '插入当前回合',
                      text: '插队',
                      part: 'float-button',
                      background: c.brandSoft,
                      foreground: c.brand,
                      border: Border.all(color: mix(c.brand, 0.28, c.border), width: px),
                      disabledOpacity: 0.45,
                      onTap: widget.canInput && !empty && !_sending ? _steer : null,
                      icon: (color) => TapIconView(TapIcon.zap, size: 13.5 * px, color: color),
                    ),
                    SizedBox(width: 5 * px),
                  ],
                  if (stopOnly)
                    _StopButton(
                      label: interruptLabel(widget.agent),
                      blocked: !widget.canInput,
                      armed: _stopArmed,
                      onTap: widget.canInput ? widget.onInterrupt : null,
                    )
                  else ...[
                    _RoundButton(
                      label: _canOfflineStash && !empty
                          ? '连上后发送'
                          : _editing
                          ? '保存'
                          : queueing
                          ? '加入队列'
                          : '发送',
                      text: _canOfflineStash && !empty
                          ? '暂存'
                          : queueing && !_directCommand && !empty
                          ? '排队'
                          : null,
                      states: {if (!widget.canInput && !_canOfflineStash) 'blocked'},
                      background: c.brandFill,
                      foreground: c.brandFg,
                      disabledOpacity: 0.35,
                      onTap: (widget.canInput || _canOfflineStash) && !empty && !_sending ? _send : null,
                      icon: (color) => _sending
                          ? Spinner(size: 16 * px, color: color)
                          : TapIconView(
                              _canOfflineStash && !empty
                                  ? TapIcon.clock
                                  : _editing
                                  ? TapIcon.check
                                  : queueing && !_directCommand
                                  ? TapIcon.listPlus
                                  : TapIcon.arrowUp,
                              size: _canOfflineStash || (queueing && !_directCommand) ? 14 * px : 18 * px,
                              stroke: 2,
                              color: color,
                            ),
                    ),
                    // 忙碌期間即使有草稿也在右側保留獨立緊湊紅色停止圓鈕，不必刪草稿才能中斷。
                    if (showStop) ...[
                      SizedBox(width: 5 * px),
                      _StopButton(
                        label: interruptLabel(widget.agent),
                        blocked: !widget.canInput,
                        armed: _stopArmed,
                        onTap: widget.canInput ? widget.onInterrupt : null,
                      ),
                    ],
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
    // 斜杠建議與 @ 引用的清單浮在輸入卡上方（FloatPortal：排版照 OverlayPortal 跟著輸入卡，語意接在撐滿畫面的宿主底下，
    // iOS 照手指的位置找得到；不擋後面的語意，打字時頁面照樣可用），寬度照輸入卡。
    // 插件的提示浮在輸入卡右上方（另一層，跟著輸入卡的位置）。
    return KeyboardBarScope(
      active: focused && (widget.canInput || _canOfflineStash) && !_sending,
      actions: _keyboardBarActions(context),
      child: LayoutBuilder(
        builder: (context, box) => FloatPortal(
          controller: _notes,
          overlayChildBuilder: (context) => _noteLayer(context, box.maxWidth),
          child: FloatPortal(
            controller: _menu,
            onPop: _dismissFloatingMenu,
            overlayChildBuilder: (context) => _floatingMenu(context, box.maxWidth),
            // 聚焦時主題的光圈（--composer-ring）沿著邊框淡入（`.composer:focus-within::after`）。
            child: CompositedTransformTarget(
              key: _cardKey,
              link: _link,
              child: ThemePart(
                part: 'composer',
                states: {if (focused) 'focused', if (!widget.canInput && !_canOfflineStash) 'blocked'},
                effects: false,
                builder: (context, part) => ComposerRing(
                  focused: focused,
                  borderRadius: part.hasRadius ? part.radiusOver(radius, scale: px) : radius,
                  child: card(part),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 插件的提示（`.zhtw-note-anchor`）：絕對定位在輸入卡的框裡面，右緣往內 8、底邊在上緣往上 8（框 1：對外框是 9、7），
  /// 最寬到輸入卡寬減 16。
  Widget _noteLayer(BuildContext context, double width) {
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final notes = [for (final addon in widget.addons) ?addon.note(context)];
    if (notes.isEmpty) return const SizedBox.shrink();
    return CompositedTransformFollower(
      link: _link,
      targetAnchor: Alignment.topRight,
      followerAnchor: Alignment.bottomRight,
      offset: Offset(-9 * px, -7 * px),
      child: Align(
        alignment: Alignment.bottomRight,
        child: TextFieldTapRegion(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: math.max(0.0, width - 2 * px - 16 * px)),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.end, children: notes),
          ),
        ),
      ),
    );
  }

  /// 正在編輯排隊的訊息（`.composer-editing`）：「编辑排队的第 N 条」，右邊「取消编辑」。
  Widget _editingNote(TapColors c) => Padding(
    padding: const EdgeInsets.fromLTRB(12, 7, 12, 0),
    child: Row(
      children: [
        TapIconView(TapIcon.pencil, size: 13, color: c.brand),
        const SizedBox(width: 6),
        Expanded(
          child: Text('编辑排队的第 ${widget.editing} 条', style: TapText.sans(11.1429, height: 16.7143, color: c.brand)),
        ),
        Semantics(
          container: true,
          button: true,
          label: '取消编辑',
          excludeSemantics: true,
          // `.composer-editing .text-button`：按著時品牌色薄染的底（`.text-button:active`）。
          child: PressFill(
            onTap: _sending ? null : widget.onCancelEdit,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              child: Text(
                '取消编辑',
                style: TapText.sans(11.1429, height: 16.7143, weight: FontWeight.w500, color: c.brand),
              ),
            ),
          ),
        ),
      ],
    ),
  );

  /// 直接送出前的確認（`.composer-confirm`）。
  Widget _confirmCard(TapColors c) {
    final action = _confirm!;
    return Container(
      margin: const EdgeInsets.fromLTRB(10, 10, 10, 0),
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
      decoration: BoxDecoration(
        color: c.warningSoft,
        borderRadius: BorderRadius.circular(TapSizes.radiusMd),
        border: Border.all(color: c.warning.withValues(alpha: 0.35)),
      ),
      child: Semantics(
        container: true,
        label: '确认发送',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '${agentName(widget.agent)} 刚发出提醒，可能正在等你选择；发送会先粘贴再按回车，回车可能直接确认当前选项。',
              style: TapText.sans(11.6071, height: 18.5714, color: c.fg2),
            ),
            const SizedBox(height: 8),
            Wrap(
              alignment: WrapAlignment.end,
              spacing: 6,
              runSpacing: 6,
              children: [
                TapButton(label: '取消', small: true, onPressed: () => setState(() => _confirm = null)),
                if (action == _Action.send)
                  TapButton(label: '只粘贴', small: true, onPressed: () => _deliver(_Action.paste)),
                TapButton(
                  label: action == _Action.steer ? '仍然插入' : '仍然发送',
                  small: true,
                  primary: true,
                  onPressed: () => _deliver(action),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 一排的左右兩組（`.composer-row`：兩端對齊、中間至少 8）：放得下時照各自的寬度；放不下時照 CSS 的
/// flex-shrink，兩組照原本的寬度按比例縮（裡面能縮的是審批模式、模型的字，按鈕不縮）。
class SplitRow extends MultiChildRenderObjectWidget {
  SplitRow({super.key, required Widget start, required Widget end, this.gap = 8, this.keepStartWidth = false})
    : super(children: [start, end]);

  final double gap;
  final bool keepStartWidth;

  @override
  RenderObject createRenderObject(BuildContext context) => RenderSplitRow(gap, keepStartWidth);

  @override
  void updateRenderObject(BuildContext context, RenderSplitRow renderObject) => renderObject
    ..gap = gap
    ..keepStartWidth = keepStartWidth;
}

class _SplitParentData extends ContainerBoxParentData<RenderBox> {}

class RenderSplitRow extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _SplitParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _SplitParentData> {
  RenderSplitRow(this._gap, this._keepStartWidth);

  bool _keepStartWidth;
  set keepStartWidth(bool value) {
    if (value == _keepStartWidth) return;
    _keepStartWidth = value;
    markNeedsLayout();
  }

  double _gap;
  set gap(double value) {
    if (value == _gap) return;
    _gap = value;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _SplitParentData) child.parentData = _SplitParentData();
  }

  /// 兩組各分到多寬。
  (double, double) _widths(double max) {
    final start = firstChild!;
    final end = childAfter(start)!;
    final a = start.getMaxIntrinsicWidth(double.infinity);
    final b = end.getMaxIntrinsicWidth(double.infinity);
    final room = math.max(0.0, max - _gap);
    if (a + b <= room || a + b == 0) return (a, b);
    // 手機左側保留原寬不被長模型名稱壓窄，但先確保右側不可縮按鈕（插隊、排隊、停止）有足夠空間不被擠出卡片。
    if (_keepStartWidth) {
      final endMin = math.min(end.getMinIntrinsicWidth(double.infinity), room);
      final startW = math.min(a, math.max(0.0, room - endMin));
      return (startW, math.max(0.0, room - startW));
    }
    final over = a + b - room;
    return (a - over * a / (a + b), b - over * b / (a + b));
  }

  @override
  double computeMinIntrinsicWidth(double height) => 0;

  @override
  double computeMaxIntrinsicWidth(double height) {
    final start = firstChild!;
    return start.getMaxIntrinsicWidth(height) + _gap + childAfter(start)!.getMaxIntrinsicWidth(height);
  }

  @override
  double computeMinIntrinsicHeight(double width) {
    final start = firstChild!;
    return math.max(
      start.getMinIntrinsicHeight(double.infinity),
      childAfter(start)!.getMinIntrinsicHeight(double.infinity),
    );
  }

  @override
  double computeMaxIntrinsicHeight(double width) {
    final start = firstChild!;
    return math.max(
      start.getMaxIntrinsicHeight(double.infinity),
      childAfter(start)!.getMaxIntrinsicHeight(double.infinity),
    );
  }

  @override
  Size computeDryLayout(BoxConstraints constraints) {
    final start = firstChild!;
    final end = childAfter(start)!;
    final (a, b) = _widths(constraints.maxWidth);
    final height = math.max(
      start.getDryLayout(BoxConstraints(maxWidth: a, maxHeight: constraints.maxHeight)).height,
      end.getDryLayout(BoxConstraints(maxWidth: b, maxHeight: constraints.maxHeight)).height,
    );
    return constraints.constrain(Size(constraints.maxWidth, height));
  }

  @override
  void performLayout() {
    final start = firstChild!;
    final end = childAfter(start)!;
    final (a, b) = _widths(constraints.maxWidth);
    start.layout(BoxConstraints(maxWidth: a, maxHeight: constraints.maxHeight), parentUsesSize: true);
    end.layout(BoxConstraints(maxWidth: b, maxHeight: constraints.maxHeight), parentUsesSize: true);
    size = constraints.constrain(Size(constraints.maxWidth, math.max(start.size.height, end.size.height)));
    (start.parentData! as _SplitParentData).offset = Offset(0, (size.height - start.size.height) / 2);
    (end.parentData! as _SplitParentData).offset = Offset(
      size.width - end.size.width,
      (size.height - end.size.height) / 2,
    );
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  void paint(PaintingContext context, Offset offset) => defaultPaint(context, offset);
}

/// 讓右側可縮區域（如模型與思考強度）在 [RenderSplitRow] 計算右側最小不可縮寬度時記為 0，
/// 使 `end.getMinIntrinsicWidth` 精確反映按鈕總寬。
class _ZeroMinWidth extends SingleChildRenderObjectWidget {
  const _ZeroMinWidth({required super.child});

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderZeroMinWidth();
}

class _RenderZeroMinWidth extends RenderProxyBox {
  @override
  double computeMinIntrinsicWidth(double height) => 0;
}

/// 中斷鍵的名稱：有適配器的（全螢幕的 TUI）送 Esc，終端送 Ctrl+C（web/src/agentKinds.ts 的 interruptKey）。
String interruptLabel(String agent) => interruptKey(agent) == 'control' ? '中断（发送 Ctrl+C）' : '中断（发送 Esc）';

/// 中斷這一輪用的鍵（加進來的 CLI 照它的設定，要等後端 /info 的清單搬過來；先當成 Ctrl+C）。
String interruptKey(String agent) => hasTranscript(agent) ? 'escape' : 'control';

/// 輸入卡與狀態列的小按鈕（`.tool-button.is-icon`）：31.6 見方、圓角 7、說明灰的圖示。給了 [text] 時是帶字的
/// `.tool-button`：手機版（寬度不到 768）照舊只有圖示（字收進無障礙名稱），其他時候圖示後面隔 5 寫字，左右留 8。
class ToolButton extends StatefulWidget {
  const ToolButton({super.key, required this.icon, required this.label, this.onTap, this.size = 17, this.text});

  final TapIcon icon;
  final String label;
  final VoidCallback? onTap;
  final double size;

  /// 圖示後面的字（「直接键入」）。
  final String? text;

  @override
  State<ToolButton> createState() => _ToolButtonState();
}

class _ToolButtonState extends State<ToolButton> {
  var _down = false;
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final enabled = widget.onTap != null;
    // 手機版是一個觸控高（--hit），電腦版 28 見方（`.tool-button.is-icon`）；滑過的灰底只給滑鼠（`@media (hover: hover)`）。
    // 電腦（滑鼠）上圖示照網頁端的 CSS 像素（`size={17}` 是 17px），乘 desktopPx。
    final touch = UiScale.touchOf(context);
    final mobile = UiScale.mobileOf(context);
    final px = touch ? 1.0 : desktopPx;
    final side = mobile ? 31.6 : 28 * px;
    final lit = _down || (_hover && enabled && !touch);
    final color = lit ? c.fg : c.mutedFg;
    final text = mobile ? null : widget.text;
    final icon = TapIconView(widget.icon, size: widget.size * px, color: color);
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm * 7 / 8,
      unit: px,
      onPress: (down) => setState(() => _down = down),
      child: Semantics(
        container: true,
        button: true,
        enabled: enabled,
        label: widget.label,
        excludeSemantics: true,
        child: MouseRegion(
          onEnter: (_) => setState(() => _hover = true),
          onExit: (_) => setState(() => _hover = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: enabled ? (_) => setState(() => _down = true) : null,
            onTapCancel: () => setState(() => _down = false),
            onTapUp: (_) => setState(() => _down = false),
            onTap: widget.onTap,
            child: Opacity(
              opacity: enabled ? 1 : 0.4,
              child: AnimatedContainer(
                duration: TapMotion.fast,
                width: text == null ? side : null,
                height: side,
                // 帶字的：左右 8、圖示與字隔 5（`.tool-button` 的 padding 與 gap，固定的 CSS 像素）。
                padding: text == null ? null : EdgeInsets.symmetric(horizontal: 8 * px),
                decoration: BoxDecoration(
                  color: lit ? c.muted : const Color(0x00000000),
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8),
                ),
                alignment: Alignment.center,
                child: text == null
                    ? icon
                    : Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          icon,
                          SizedBox(width: 5 * px),
                          // `calc(12.5 * var(--u))`，行高照頁面的 1.5。
                          Text(text, maxLines: 1, style: TapText.sans(11.6071, height: 17.4107, color: color)),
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

/// 送出鍵、⚡、中斷鍵的大小：手機版一個觸控高，電腦版 32（`.send-button`）。
double _roundSide(BuildContext context) =>
    UiScale.mobileOf(context) ? 31.6 : 32 * (UiScale.touchOf(context) ? 1.0 : desktopPx);

/// 圓形的送出鍵、⚡（`.send-button`、`.steer-button`）：手機版 31.6 見方、電腦版 32（見 [_roundSide]）；
/// 有 [text] 時改為同高膠囊（「插队」「排队」），忙碌狀態下防誤觸並明確區分語意。主題的掛勾樣式照 [part]。
class _RoundButton extends StatelessWidget {
  const _RoundButton({
    required this.label,
    required this.background,
    required this.foreground,
    required this.disabledOpacity,
    required this.icon,
    this.text,
    this.border,
    this.part = 'send-button',
    this.states = const {},
    this.onTap,
  });

  final String label;
  final String? text;
  final Border? border;
  final Color background;
  final Color foreground;
  final double disabledOpacity;
  final Widget Function(Color color) icon;
  final String part;
  final Set<String> states;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null;
    final side = _roundSide(context);
    final k = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final pill = text != null;
    return FocusTap(
      onTap: onTap,
      radius: pill ? TapSizes.radiusPill : side / 2,
      unit: k,
      child: Semantics(
        container: true,
        button: true,
        enabled: enabled,
        label: label,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: AnimatedOpacity(
            duration: TapMotion.fast,
            opacity: enabled ? 1 : disabledOpacity,
            child: ThemePart(
              part: part,
              states: states,
              disabled: !enabled,
              builder: (context, style) {
                final ink = style.textColor(inherited: foreground) ?? foreground;
                return Container(
                  width: pill ? null : side,
                  height: side,
                  padding: pill ? EdgeInsets.symmetric(horizontal: 7 * k) : null,
                  decoration: PartSurface(
                    style,
                    color: background,
                    border: border,
                    shape: pill ? BoxShape.rectangle : BoxShape.circle,
                    radius: pill ? BorderRadius.circular(TapSizes.radiusPill) : null,
                    current: foreground,
                    scale: k,
                    box: pill ? null : Size.square(side),
                  ).decoration(context),
                  alignment: Alignment.center,
                  child: pill
                      ? Row(
                          mainAxisSize: MainAxisSize.min,
                          spacing: 3 * k,
                          children: [
                            icon(ink),
                            Text(
                              text!,
                              maxLines: 1,
                              softWrap: false,
                              style: TapText.sans(
                                10.6786,
                                height: 10.6786 * 1.2,
                                weight: FontWeight.w500,
                                letterSpacing: noSpacing,
                                color: ink,
                              ),
                            ),
                          ],
                        )
                      : icon(ink),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

/// 中斷鍵（`.send-button.is-stop`）：紅色實心圓、白色方塊。剛進入忙碌的 0.6 秒淡色、按不下去（由宿主 [_ComposerState]
/// 單次計時傳入 [armed]，避免忙碌期間打字反覆重計 600ms）。
class _StopButton extends StatelessWidget {
  const _StopButton({required this.label, this.blocked = false, this.armed = true, this.onTap});

  final String label;

  /// 輸入權在另一台（`.composer.is-blocked .send-button`，主題的掛勾狀態 blocked）。
  final bool blocked;
  final bool armed;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final enabled = onTap != null;
    // 暖深紅微透底配柔紅方芯，與暖陶土橘協調不刺眼。
    final bg = dark ? mix(c.destructive, 0.18, c.panelBg) : mix(c.destructive, 0.10, c.panelBg);
    final borderColor = dark ? mix(c.destructive, 0.45, c.border) : mix(c.destructive, 0.35, c.border);
    final square = dark ? mix(const Color(0xffffffff), 0.25, c.destructive) : c.destructive;
    return FocusTap(
      onTap: onTap,
      enabled: enabled && armed,
      radius: _roundSide(context) / 2,
      unit: k,
      child: Semantics(
        container: true,
        button: true,
        enabled: enabled && armed,
        label: label,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: enabled && armed ? onTap : null,
          child: AnimatedOpacity(
            duration: TapMotion.fast,
            opacity: !enabled ? 0.35 : (armed ? 1 : 0.4),
            // 主題的掛勾樣式（`[data-part="send-button"][data-state~="working"]`）：底、圓角、陰影、方塊的顏色。
            child: ThemePart(
              part: 'send-button',
              states: {'working', if (blocked) 'blocked'},
              disabled: !(enabled && armed),
              builder: (context, style) {
                final side = _roundSide(context);
                return Container(
                  width: side,
                  height: side,
                  decoration: PartSurface(
                    style,
                    color: bg,
                    border: Border.all(color: borderColor, width: k),
                    shape: BoxShape.circle,
                    current: square,
                    scale: k,
                    box: Size.square(side),
                  ).decoration(context),
                  alignment: Alignment.center,
                  // lucide 的 Square（13px、線寬 2.5、填滿）：18 見方、圓角 2 的方塊加上外擴半條線寬。
                  child: Container(
                    width: (18 + 2.5) * 13 / 24,
                    height: (18 + 2.5) * 13 / 24,
                    decoration: BoxDecoration(
                      color: style.textColor(inherited: square) ?? square,
                      borderRadius: BorderRadius.circular((2 + 1.25) * 13 / 24),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

/// 50 條歷史提示選擇面板（鍵盤條「历史」與移動網頁「+」選單共用）：倒序列出近期發送過的提示，點擊直接填入草稿。
Future<void> showComposerHistorySheet(
  BuildContext context, {
  required ValueNotifier<HistoryState> history,
  required TextEditingController controller,
  FocusNode? focusNode,
}) => showSheet<void>(
  context,
  title: '历史提示',
  builder: (sheetContext) => _ComposerHistorySheetBody(
    history: history,
    onPick: (text) {
      Navigator.of(sheetContext).pop();
      controller.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
      focusNode?.requestFocus();
    },
  ),
);

class _ComposerHistorySheetBody extends StatefulWidget {
  const _ComposerHistorySheetBody({required this.history, required this.onPick});

  final ValueNotifier<HistoryState> history;
  final ValueChanged<String> onPick;

  @override
  State<_ComposerHistorySheetBody> createState() => _ComposerHistorySheetBodyState();
}

class _ComposerHistorySheetBodyState extends State<_ComposerHistorySheetBody> {
  final _query = TextEditingController();

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    final needle = _query.text.trim().toLowerCase();
    final entries = widget.history.value.entries.reversed
        .where((entry) => needle.isEmpty || entry.toLowerCase().contains(needle))
        .toList();
    final fieldStyle = TapText.sans(13, height: 18, color: c.fg);
    final safeBottom = MediaQuery.paddingOf(context).bottom;
    return Padding(
      padding: EdgeInsets.fromLTRB(16 * px, 12 * px, 16 * px, math.max(16 * px, safeBottom + 12)),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            height: 36 * px,
            margin: EdgeInsets.only(bottom: 10 * px),
            padding: EdgeInsets.symmetric(horizontal: 10 * px),
            decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusMd * px)),
            child: Row(
              spacing: 8 * px,
              children: [
                TapIconView(TapIcon.search, size: 15 * px, color: c.mutedFg),
                Expanded(
                  child: CupertinoTextField(
                    cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                    controller: _query,
                    autofocus: !touch,
                    decoration: null,
                    padding: EdgeInsets.zero,
                    style: fieldStyle,
                    placeholder: '筛选历史提示',
                    placeholderStyle: fieldStyle.copyWith(color: c.mutedFg),
                    cursorColor: c.brand,
                    onChanged: (_) => setState(() {}),
                  ),
                ),
                if (_query.text.isNotEmpty)
                  TouchHitPad(
                    enabled: touch,
                    minWidth: 34,
                    minHeight: 34,
                    child: Semantics(
                      container: true,
                      button: true,
                      label: '清除筛选',
                      excludeSemantics: true,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () {
                          _query.clear();
                          setState(() {});
                        },
                        child: TapIconView(TapIcon.x, size: 14 * px, color: c.mutedFg),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          if (entries.isEmpty)
            Padding(
              padding: EdgeInsets.symmetric(vertical: 28 * px),
              child: Text(
                widget.history.value.entries.isEmpty ? '暂无历史提示' : '没有匹配的历史提示',
                textAlign: TextAlign.center,
                style: TapText.sans(12.2, height: 18, color: c.mutedFg),
              ),
            )
          else
            Flexible(
              child: ListView.separated(
                shrinkWrap: true,
                itemCount: entries.length,
                separatorBuilder: (context, index) => SizedBox(height: 6 * px),
                itemBuilder: (context, index) {
                  final text = entries[index];
                  return FocusTap(
                    onTap: () => widget.onPick(text),
                    radius: TapSizes.radiusMd * px,
                    unit: px,
                    child: Semantics(
                      container: true,
                      button: true,
                      label: text,
                      excludeSemantics: true,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => widget.onPick(text),
                        child: Container(
                          padding: EdgeInsets.symmetric(horizontal: 12 * px, vertical: 10 * px),
                          decoration: BoxDecoration(
                            color: c.surface,
                            border: Border.all(color: c.border),
                            borderRadius: BorderRadius.circular(TapSizes.radiusMd * px),
                          ),
                          child: Text(
                            text,
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                            style: TapText.sans(12.5, height: 18.8, color: c.fg),
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
        ],
      ),
    );
  }
}

/// 全屏草稿編輯面板（鍵盤條「全屏」與移動網頁「+」選單共用）：含實時字數統計、清空草稿（支援撤銷）與完成／發送動作。
Future<void> showFullscreenDraftSheet(
  BuildContext context, {
  required TextEditingController controller,
  required String placeholder,
  FocusNode? focusNode,
  Uint8List? Function(String path)? pillImage,
  VoidCallback? onSend,
  String sendLabel = '发送',
}) => showSheet<void>(
  context,
  title: '全屏编辑',
  wide: true,
  height: 560,
  builder: (sheetContext) => _FullscreenDraftBody(
    controller: controller,
    placeholder: placeholder,
    pillImage: pillImage,
    sendLabel: sendLabel,
    onDone: () {
      Navigator.of(sheetContext).pop();
      focusNode?.requestFocus();
    },
    onSend: onSend == null
        ? null
        : () {
            Navigator.of(sheetContext).pop();
            onSend();
          },
  ),
);

class _FullscreenDraftBody extends StatefulWidget {
  const _FullscreenDraftBody({
    required this.controller,
    required this.placeholder,
    required this.sendLabel,
    required this.onDone,
    this.pillImage,
    this.onSend,
  });

  final TextEditingController controller;
  final String placeholder;
  final String sendLabel;
  final VoidCallback onDone;
  final Uint8List? Function(String path)? pillImage;
  final VoidCallback? onSend;

  @override
  State<_FullscreenDraftBody> createState() => _FullscreenDraftBodyState();
}

class _FullscreenDraftBodyState extends State<_FullscreenDraftBody> {
  final _focus = FocusNode(debugLabel: 'fullscreen-draft');
  final _codes = PillCodes();
  late final _field = PillFieldController(_codes);
  var _syncing = false;

  void _fieldChanged() {
    if (_syncing) return;
    final next = pillFieldToDraftValue(_codes, _field.value);
    if (next == widget.controller.value) return;
    _syncing = true;
    try {
      widget.controller.value = next;
    } finally {
      _syncing = false;
    }
  }

  void _draftChanged() {
    if (_syncing) return;
    final next = draftToPillFieldValue(_codes, widget.controller.value);
    if (next == _field.value) return;
    _syncing = true;
    try {
      _field.value = next;
    } finally {
      _syncing = false;
    }
  }

  @override
  void initState() {
    super.initState();
    _draftChanged();
    _field.addListener(_fieldChanged);
    widget.controller.addListener(_draftChanged);
    widget.controller.addListener(_changed);
  }

  @override
  void dispose() {
    _field.removeListener(_fieldChanged);
    _field.dispose();
    widget.controller.removeListener(_draftChanged);
    widget.controller.removeListener(_changed);
    _focus.dispose();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  void _clear() {
    final backup = widget.controller.text;
    if (backup.isEmpty) return;
    widget.controller.clear();
    showToast(
      context,
      '已清空草稿',
      duration: const Duration(seconds: 5),
      close: '关闭提示',
      action: (
        label: '撤销',
        run: () {
          widget.controller.value = TextEditingValue(
            text: backup,
            selection: TextSelection.collapsed(offset: backup.length),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final text = widget.controller.text;
    final length = text.length;
    final empty = text.trim().isEmpty;
    final style = TapText.sans(13.5, height: 21.5, color: c.fg);
    final safeBottom = MediaQuery.paddingOf(context).bottom;
    _field.pillBuilder = (pill, index, selected) => ComposerPill(
      pill: pill,
      selected: selected,
      image: pill.image ? widget.pillImage?.call(pill.path) : null,
      onOpen: (rect) => showComposerPillMenu(
        context,
        pill: pill,
        anchor: rect,
        onRemove: () => removePillFromController(widget.controller, pill),
      ),
    );
    return Padding(
      padding: EdgeInsets.fromLTRB(16 * px, 12 * px, 16 * px, math.max(16 * px, safeBottom + 12)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: Container(
              padding: EdgeInsets.all(12 * px),
              decoration: BoxDecoration(
                color: c.composerBg,
                border: Border.all(color: c.border),
                borderRadius: BorderRadius.circular(TapSizes.radiusMd * px),
              ),
              child: Actions(
                actions: {
                  CopySelectionTextIntent: CallbackAction<CopySelectionTextIntent>(
                    onInvoke: (intent) {
                      copyPillFieldSelection(field: _field, cut: intent.collapseSelection, canCut: true);
                      return null;
                    },
                  ),
                },
                child: CupertinoTextField(
                  cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                  controller: _field,
                  focusNode: _focus,
                  autofocus: true,
                  decoration: null,
                  padding: EdgeInsets.zero,
                  style: style,
                  placeholder: widget.placeholder,
                  placeholderStyle: style.copyWith(color: c.mutedFg),
                  cursorColor: c.brand,
                  textAlignVertical: TextAlignVertical.top,
                  maxLines: null,
                  expands: true,
                  keyboardType: TextInputType.multiline,
                  textInputAction: TextInputAction.newline,
                  inputFormatters: [
                    PillBackspaceGuard(_codes),
                    PillTextFormatter(_codes),
                    DraftLimitFormatter(_codes, 50000),
                  ],
                  contextMenuBuilder: (context, state) =>
                      buildPillFieldContextMenu(context, state, field: _field, canEdit: true, acceptPasteFiles: false),
                ),
              ),
            ),
          ),
          SizedBox(height: 10 * px),
          Row(
            children: [
              Text(
                '$length / 50000 字',
                style: TapText.mono(11.1429, height: 16, color: length > 45000 ? c.warning : c.mutedFg),
              ),
              const Spacer(),
              if (length > 0) ...[
                TapTextButton(label: '清空草稿', color: c.destructive, onPressed: _clear),
                SizedBox(width: 6 * px),
              ],
              TapButton(label: '完成', small: true, onPressed: widget.onDone),
              if (widget.onSend != null) ...[
                SizedBox(width: 6 * px),
                TapButton(label: widget.sendLabel, small: true, primary: true, onPressed: empty ? null : widget.onSend),
              ],
            ],
          ),
        ],
      ),
    );
  }
}
