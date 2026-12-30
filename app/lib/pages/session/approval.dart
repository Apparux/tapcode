// 對話最後的「在等你」卡片（手機版）：CLI 經 hook 交來的權限請求（允许、本会话都允许、拒绝、拒绝并说明、在终端里选）、
// 提問（AskUserQuestion：每題的選項、可多選、「其他」自己寫、提交回答、不回答、在终端里答）、啟動時問要不要信任
// 資料夾或新的 hook、CLI 自己開的選單（列成按鈕，點了替你選），以及只有終端提醒的等你（CLI 正在做的那一步寫在
// 卡片上）。對應 web/src/Conversation.tsx 的 chat-approval 那一段、QuestionForm、DenyNote、AskLead、ApprovalFields、
// ApprovalDetail，與 styles.css 的 .chat-approval、.approval-*、.ask-*、.note-field。按鈕照對話區的寬換排法（styles.css 的
// `@container (max-width: 540px)`）：窄的（手機）兩個一列撐滿、「在终端里选」獨佔最後一列靠右；寬的（電腦）是照字寬的小按鈕
// 一列，「在终端里选」同一列靠右。命令照語法上色（ui/shell_text.dart）。
// 對話頁不出現終端畫面：讀不到 CLI 的選單時寫「未能识别选项」，後面接「在终端中处理」（切到終端畫面）；執行內核讀得出
// 等待畫面的選項時列成選項按鈕（screen_keys.dart）。讀不到提問前的說明時寫出原因，給「到终端查看」，少了交出說明的 hook
// 時另有「重新连接」（[AskLeadCard]）。
// 「其他」與「拒绝并说明」的欄位跟輸入卡一樣接上插件（addon_field.dart：繁體轉換的「转为繁体」、同步預覽、送出前自動轉換）。
import 'dart:async';
import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart' show SelectionArea;

import '../../api/models.dart';
import '../../cli/agy_permissions.dart';
import '../../cli/index.dart' show cliOf;
import '../../logic/approval_flow.dart' show ApprovalDecide, Decision, optionDecision, summaryPreviewsDetail;
import '../../logic/cli_menu.dart' show MenuKind;
import '../../logic/transcript.dart' show ToolStep, toolLabel;
import '../../plugins/composer_addons.dart' show prepareSendWith;
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../ui/code_tones.dart';
import '../../ui/context_menu.dart' show contextMenuOpen;
import '../../ui/controls.dart';
import '../../ui/cursor_blink.dart';
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/keyboard_bar.dart' show appInputFocused;
import '../../ui/markdown.dart' show MarkdownView;
import '../../ui/menu_focus.dart' show MenuFocus;
import '../../ui/no_select_tap.dart';
import '../../ui/outset.dart' show chatOutset;
import '../../ui/page_sheet.dart' show showPageSheet;
import '../../ui/sheet.dart' show showSheet;
import '../../ui/shell_text.dart';
import '../../ui/theme_part.dart';
import '../../ui/ui_scale.dart';
import 'addon_field.dart';
import 'chat_pane.dart';
import 'composer.dart' show agentName;
import 'conversation.dart' show ChatScrollHold;
import 'screen_keys.dart';

export '../../logic/approval_flow.dart' show ApprovalDecide, Decision;

/// 卡片上正在送出的是哪一個（按鈕轉圈、其他的先按不下）。`explain` 是拒絕並說明，`option:<序號>` 是終端畫面審批的原生
/// 選項；其他不對應按鈕的值（例如作答失敗後等新卡片）只讓按鈕先按不下、不轉圈。
typedef Approving = String?;

/// 作答失敗時寫在卡片上的原因（紅字）與可以接著做的事（例如「进入终端」）。
typedef ApprovalNotice = ({String text, String? action, VoidCallback? onAction});

/// 卡片底色是淡黃（警示），提問是平常的卡片色；字 13×縮放、行高 1.55。
const _text = 12.0714;
const _line = 1.55;

/// 判斷此審批是否為長計畫審批（ExitPlanMode）。
bool _isPlanApproval(Approval approval) =>
    approval.tool == 'ExitPlanMode' ||
    approval.tool.toLowerCase() == 'exitplanmode' ||
    (approval.detailKind == 'markdown' && approval.tool.toLowerCase().contains('plan'));

/// 展開／收起卡片內區塊時鎖定外層倒排對話清單的捲動位置，防止畫面跳動或誤判為上翻歷史（[ChatScrollHold]）。
void _holdCardGrowth(BuildContext context, VoidCallback mutate) {
  final scrollable = Scrollable.maybeOf(context);
  final start = scrollable?.position;
  final pinned = start != null && start.hasContentDimensions && start.pixels - start.minScrollExtent < 48;
  double? measureTop() {
    final box = context.findRenderObject();
    final viewport = scrollable?.context.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize || viewport is! RenderBox) return null;
    return box.localToGlobal(Offset.zero, ancestor: viewport).dy;
  }

  final before = measureTop();
  mutate();
  if (before == null) return;
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (!context.mounted) return;
    final after = measureTop();
    final position = Scrollable.maybeOf(context)?.position;
    if (after == null || position == null || !position.hasContentDimensions) return;
    final target = pinned
        ? position.minScrollExtent
        : (position.pixels + before - after).clamp(position.minScrollExtent, position.maxScrollExtent);
    if (target == position.pixels) return;
    final hold = ChatScrollHold.of(context);
    if (hold == null) {
      position.jumpTo(target);
    } else {
      hold(() => position.jumpTo(target));
    }
  });
}

/// 卡片內限高捲動區統一越界接力：滑到邊界時把剩餘捲動量平滑交回外層對話清單，不吃掉手勢。
class _RelayScrollView extends StatelessWidget {
  const _RelayScrollView({this.scrollKey, this.padding, required this.child});

  final Key? scrollKey;
  final EdgeInsetsGeometry? padding;
  final Widget child;

  @override
  Widget build(BuildContext context) => NotificationListener<OverscrollNotification>(
    onNotification: (event) {
      final outer = Scrollable.maybeOf(context, axis: Axis.vertical)?.position;
      if (outer == null || event.depth != 0 || event.dragDetails == null) return false;
      final direction = event.metrics.axisDirection == outer.axisDirection ? 1 : -1;
      outer.pointerScroll(direction * event.overscroll);
      return false;
    },
    child: SingleChildScrollView(
      key: scrollKey,
      primary: false,
      padding: padding,
      physics: const ClampingScrollPhysics(),
      child: child,
    ),
  );
}

/// 卡片裡的固定 CSS 像素（圖示、間距、內距、框線）在滑鼠操作時乘多少：電腦上整個畫面放大 14/13，乘 desktopPx 才是網頁端的
/// 實際像素數。字級跟著介面大小，照觸控的數寫、不乘。
double _px(BuildContext context) => UiScale.touchOf(context) ? 1.0 : desktopPx;

class WaitingCard extends StatefulWidget {
  const WaitingCard({
    super.key,
    required this.agent,
    this.approval,
    this.message,
    this.startup,
    this.startupPath,
    this.approving,
    this.trusting = false,
    this.onDecide,
    this.onTrust,
    required this.onTerminal,
    this.markdown,
    this.menu,
    this.onMenuPick,
    this.onMenuToggle,
    this.onMenuSubmit,
    this.onMenuWriteIn,
    this.onMenuSkip,
    this.onAllowPrefixRules,
    this.open,
    this.askLead,
    this.fieldAddons,
    this.notice,
    this.terminalOnly = false,
    this.screen,
    this.onScreenChoose,
    this.menuReading = false,
    this.screenInputHere = true,
    this.onScreenTakeInput,
  });

  final String agent;

  /// CLI 經 hook 交來的請求；沒有時只是終端提醒（或啟動時的選擇畫面）。
  final Approval? approval;

  /// 終端提醒的內容（沒有請求時寫在卡片上）。
  final String? message;

  /// 啟動時停在選擇畫面：`trust`（信任資料夾）、`hooks`（信任新的 hook）。
  final String? startup;
  final String? startupPath;
  final Approving approving;
  final bool trusting;

  /// 交回決定：`message` 是拒絕並說明的話，`answers` 是提問的回答（題目 → 選的或寫的），`option`、`persist` 是終端畫面
  /// 審批上按的原生選項（見 [ApprovalDecide]）。
  final ApprovalDecide? onDecide;
  final VoidCallback? onTrust;
  final VoidCallback onTerminal;

  /// 畫 Markdown（提問前的說明）；沒給時照原文。
  final Widget Function(String text)? markdown;

  /// CLI 自己開的選單（換模型時的確認…），讀得到時列在卡片上，點一下就替你選（不必切到終端）。
  final WaitingMenu? menu;
  final ValueChanged<int>? onMenuPick;
  final ValueChanged<int>? onMenuToggle;
  final VoidCallback? onMenuSubmit;
  final void Function(String text, {int? trigger})? onMenuWriteIn;
  final VoidCallback? onMenuSkip;

  /// Antigravity 命令審批卡片：將指定前綴規則寫入全域 settings.json 並同時送出單次允許；成功回傳 null，失敗回傳錯誤說明。
  final Future<String?> Function(List<String> rules, int approveItemNumber)? onAllowPrefixRules;

  /// CLI 正在做、還沒有結果的那一步（紀錄的 `open`）：沒有經 hook 交來的請求時，寫在卡片上（命令照語法上色）。
  final ToolStep? open;

  /// 提問前的說明（會話畫面照 logic/ask_lead.dart 決定）：沒有時不放。
  final AskLeadCard? askLead;

  /// 「其他」與「拒绝并说明」欄位上的插件（會話畫面照這個會話建）；沒給時只有輸入框。
  final FieldAddons? fieldAddons;

  /// 作答失敗的原因（照回應的代碼，會話畫面決定寫什麼、給什麼按鈕）；沒有失敗時是 null。
  final ApprovalNotice? notice;

  /// 終端裡的權限確認或提問由執行內核負責、這一次沒有建卡（已收場、認不出、改到終端裡選之後）：頁面不接手成可以按的
  /// 卡片，只寫在等你選擇並給「在终端里选」。
  final bool terminalOnly;

  /// 終端畫面上的等待區域（執行內核負責這個 CLI 的畫面審批、宣告 `capabilities.screenKeys` 時，經該會話的串流送來的
  /// `screen` 訊息；會話清單只帶指紋與代數）。沒有卡片時照它讀出的選項（`choices`）列成選項按鈕，讀不出時寫「未能识别选项」；
  /// 有卡片時只用它的「查看完整命令」（展開 CLI 的命令預覽）。卡片上不顯示畫面原文。
  final ScreenWait? screen;
  final ScreenChoiceSend? onScreenChoose;

  /// 還在讀 CLI 的選單（會話畫面的 `menuWait` 之內）：沒有選單時先寫「正在读取选项…」，讀不到才寫「未能识别选项」。
  final bool menuReading;

  /// 這台持有輸入權（選項照它停用）；沒有時 [onScreenTakeInput] 是「切换到这台」。
  final bool screenInputHere;
  final VoidCallback? onScreenTakeInput;

  @override
  State<WaitingCard> createState() => _WaitingCardState();
}

class _WaitingCardState extends State<WaitingCard> {
  /// 「拒绝并说明」展開的是哪一個請求。
  String? _explaining;

  /// 終端畫面審批上按了要寫入設定文件的那一項，等你再確認一次（選項的序號）；換了請求就收起。
  int? _confirmPersist;

  /// 原生提問卡「输入其他回答…」展開的觸發編號；切換選單時重設。
  int? _writeInTrigger;
  final _writeInController = TextEditingController();
  final _writeInField = GlobalKey<AddonFieldState>();

  @override
  void didUpdateWidget(WaitingCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 卡片換了請求（整張卡片不跟著請求重建，免得閃一下）：上一個請求的確認與說明欄收起。
    if (oldWidget.approval?.id != widget.approval?.id) {
      _confirmPersist = null;
    }
    if (oldWidget.menu?.title != widget.menu?.title || oldWidget.menu?.textInput != widget.menu?.textInput) {
      if (!(widget.menu?.textInput ?? false)) {
        _writeInTrigger = null;
        _writeInController.clear();
      }
    }
  }

  @override
  void dispose() {
    _writeInController.dispose();
    super.dispose();
  }

  Future<void> _submitWriteIn(WaitingMenu menu) async {
    final raw = _writeInController.text.trim();
    if (raw.isEmpty) return;
    final field = _writeInField.currentState;
    final text = field != null && field.hasAddons ? await field.prepare(raw) : raw;
    if (!mounted || text == null || text.trim().isEmpty) return;
    widget.onMenuWriteIn?.call(text.trim(), trigger: menu.textInput ? null : _writeInTrigger);
  }

  /// 展開、收起「拒绝并说明」的說明欄：鎖定外層倒排捲動避免跳屏（見 [_holdCardGrowth]）。
  void _explain(String? id) => _holdCardGrowth(context, () => setState(() => _explaining = id));

  /// 打開長計畫（ExitPlanMode）全屏閱讀面板：完整 Markdown + 點擊段落引用批注 + 吸底批准／提修改意見。
  void _openPlanFullscreen(Approval approval) {
    final text = approval.detail ?? '';
    if (text.isEmpty) return;
    final decide = widget.onDecide;
    Widget bodyBuilder(BuildContext sheetContext) => _PlanFullscreenBody(
      text: text,
      agent: agentName(widget.agent),
      busy: widget.approving != null,
      addons: widget.fieldAddons,
      onApprove: decide == null
          ? null
          : () {
              Navigator.of(sheetContext).pop();
              decide(Decision.allow);
            },
      onRevise: decide == null
          ? null
          : (feedback) {
              Navigator.of(sheetContext).pop();
              decide(Decision.deny, message: feedback);
            },
    );
    if (UiScale.mobileOf(context)) {
      unawaited(showPageSheet<void>(context, title: '计划全文', builder: bodyBuilder));
    } else {
      unawaited(showSheet<void>(context, title: '计划全文', wide: true, height: 680, builder: bodyBuilder));
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final approval = widget.approval;
    final asked = approval != null && approval.questions.isNotEmpty ? approval.questions : null;
    final menuKind = approval == null ? widget.menu?.kind : null;
    final isQuestion = asked != null || menuKind == MenuKind.question;
    final isApproval = (approval != null && asked == null) || menuKind == MenuKind.approval;
    final trust = approval == null && widget.startup == 'trust';
    final trustHooks = approval == null && widget.startup == 'hooks';
    // 卡片上的選項：執行內核給了等待區域，而且這一頁能送出。
    final keys = widget.screen != null && widget.onScreenChoose != null ? widget.screen : null;
    // 「查看完整命令」（展開 CLI 的命令預覽）在等待區域的選項裡的位置；沒有時是 null。
    final expand = keys?.choices?.options.indexWhere((option) => option.action == 'expand');
    final expandAt = expand == null || expand < 0 ? null : expand;
    // 沒有卡片、沒有接手的選單、不是信任的選擇：照讀出的選項列成按鈕（讀不出時寫「未能识别选项」）。
    final rawOnly = keys != null && approval == null && widget.menu == null && !trust && !trustHooks;
    final name = agentName(widget.agent);
    final title = isQuestion
        ? '等待回答'
        : isApproval
        ? '等待批准'
        : trust
        ? '等待确认：是否信任此文件夹'
        : trustHooks
        ? '等待确认：是否信任新的 hook'
        : '等待处理';
    // 為什麼要批准：CLI 寫的說明，或是哪個工具要動什麼。下面有命令或改動的全文時才寫在標題右邊，不然它自己就是內容。
    final bash = asked == null && approval != null ? _bashOf(approval) : null;
    final reason = bash != null
        ? bash.reason
        : asked == null && approval != null
        ? _reasonOf(approval)
        : null;
    final body = TapText.sans(_text, height: _text * _line, color: c.fg);
    final px = _px(context);
    final children = <Widget>[
      WaitingTitle(title: title, label: '$name $title', reason: reason),
      if (trust)
        _Trust(path: widget.startupPath, text: '第一次在这个文件夹里启动时会先问一次（换了机器、新的 worktree 也会）。信任之后它可以读、改、执行这里的文件。')
      else if (trustHooks)
        // 說明照 CLI 的適配器（`hooksTrust`）。
        _Trust(text: cliOf(widget.agent)?.hooksTrust?.prompt ?? '')
      else if (widget.menu case final menu? when approval == null)
        // `.approval-menu`：選單的標題（沒有時寫提醒的內容），下面一行副標與命令／目標詳情。
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 6 * px,
          children: [
            if (menu.title.isNotEmpty || (widget.message ?? '').isNotEmpty || (menu.subtitle ?? '').isNotEmpty)
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 2 * px,
                children: [
                  Text(
                    menu.title.isNotEmpty ? menu.title : (widget.message ?? ''),
                    style: menu.kind == MenuKind.approval
                        ? TapText.sans(11.6071, height: 11.6071 * _line, weight: FontWeight.w500, color: c.fg2)
                        : body.copyWith(fontWeight: tapWeight(FontWeight.w600)),
                  ),
                  if ((menu.subtitle ?? '').isNotEmpty)
                    Text(
                      menu.subtitle!,
                      style: TapText.sans(11.1429, height: 11.1429 * _line, color: c.mutedFg),
                    ),
                ],
              ),
            if ((menu.detail ?? '').isNotEmpty) ApprovalDetail(kind: menu.detailKind ?? 'text', text: menu.detail!),
          ],
        )
      else if (approval == null && widget.message != null && widget.message!.isNotEmpty)
        Text(widget.message!, style: body),
      if (asked != null && widget.askLead != null)
        _AskLead(
          key: ValueKey('lead:${approval?.screenFingerprint ?? approval?.id}'),
          lead: widget.askLead!,
          questionCount: asked.length,
          markdown: widget.markdown,
          onTerminal: widget.onTerminal,
        ),
      if (asked != null && widget.onDecide != null)
        QuestionForm(
          // 終端畫面的提問照畫面指紋：同一個畫面換了請求 ID（後端重新登記）時，已經選的、寫的照樣留著。
          key: ValueKey(approval!.screenFingerprint ?? approval.id),
          addons: widget.fieldAddons,
          questions: asked,
          busy: widget.approving != null || (approval.screen && !widget.screenInputHere),
          sending: widget.approving == 'answer',
          // 終端畫面的提問：能不能跳過照畫面；多選時「其他」不能跟勾選的選項一起送（後端會拒絕）。
          skippable: !approval.screen || approval.skippable,
          exclusiveOther: approval.screen,
          inputBlocked: approval.screen && !widget.screenInputHere,
          onTakeInput: widget.onScreenTakeInput,
          onAnswer: (answers) => widget.onDecide!(Decision.answer, answers: answers),
          onSkip: () => widget.onDecide!(Decision.deny),
          // 跟「在终端里选」一樣交出 terminal（Codex 的提問要先讓它在終端問）。
          onTerminal: () => widget.onDecide!(Decision.terminal),
          terminal: '在终端里答',
        )
      else if (approval != null)
        _Tool(
          approval: approval,
          named: bash == null && reason == null,
          command: bash?.command,
          onFullscreenPlan: _isPlanApproval(approval) && (approval.detail ?? '').isNotEmpty
              ? () => _openPlanFullscreen(approval)
              : null,
        )
      else if (widget.open case final open? when (widget.menu?.detail ?? '').isEmpty)
        _OpenTool(step: open),
      if (asked == null && approval != null) ?screenDetailHint(approval, expand: expandAt != null),
      if (asked == null && approval != null && widget.onDecide != null)
        ...(approval.screen
            ? approval.options.any((option) => optionDecision(option) != null)
                  ? _screenActions(context, approval, expandAt: expandAt)
                  // 認不出任何選項的語意：通用的允許、拒絕後端一定拒絕；照等待區域讀出的選項列成按鈕，讀不出時給「在终端中处理」。
                  : keys != null
                  ? [_choicesPanel(keys)]
                  : [
                      const ApprovalRule(text: screenUnreadable),
                      ApprovalActions(
                        buttons: const [],
                        terminal: '在终端中处理',
                        onTerminal: () => widget.onDecide!(Decision.terminal),
                      ),
                    ]
            : _actions(context, approval)),
      if (widget.notice case final notice? when approval != null) _NoticeRow(notice: notice),
      if (widget.menu case final menu? when approval == null && !trust && !trustHooks) ...[
        if (menu.textInput) ...[
          AddonField(
            key: _writeInField,
            controller: _writeInController,
            addons: widget.fieldAddons,
            label: '自定义回答',
            placeholder: '写下你的回答',
            minHeight: 38 * px,
            autofocus: !UiScale.touchOf(context),
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => unawaited(_submitWriteIn(menu)),
          ),
          ApprovalActions(
            buttons: [
              TapButton(
                label: '发送回答',
                small: true,
                primary: true,
                block: true,
                leading: _line,
                busy: menu.busy != null,
                onPressed: menu.busy != null || _writeInController.text.trim().isEmpty
                    ? null
                    : () => unawaited(_submitWriteIn(menu)),
              ),
              if (widget.onMenuSkip != null)
                TapButton(
                  label: '返回选项',
                  small: true,
                  block: true,
                  leading: _line,
                  onPressed: menu.busy != null ? null : widget.onMenuSkip,
                ),
            ],
            terminal: '在终端里答',
            onTerminal: widget.onTerminal,
          ),
        ] else if (menu.multiSelect) ...[
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 6 * px,
            children: [
              for (final item in menu.items)
                if (!item.writeIn)
                  _Option(
                    label: item.label,
                    multi: true,
                    on: item.checked ?? false,
                    onTap: menu.busy != null ? () {} : () => widget.onMenuToggle?.call(item.number),
                  ),
            ],
          ),
          if (_writeInTrigger != null)
            AddonField(
              key: _writeInField,
              controller: _writeInController,
              addons: widget.fieldAddons,
              label: '自定义回答',
              placeholder: '写下你的回答',
              minHeight: 38 * px,
              autofocus: !UiScale.touchOf(context),
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) => unawaited(_submitWriteIn(menu)),
            ),
          ApprovalActions(
            buttons: [
              if (_writeInTrigger != null) ...[
                TapButton(
                  label: '发送回答',
                  small: true,
                  primary: true,
                  block: true,
                  leading: _line,
                  busy: menu.busy != null,
                  onPressed: menu.busy != null || _writeInController.text.trim().isEmpty
                      ? null
                      : () => unawaited(_submitWriteIn(menu)),
                ),
                TapButton(
                  label: '取消',
                  small: true,
                  block: true,
                  leading: _line,
                  onPressed: menu.busy != null
                      ? null
                      : () => setState(() {
                          _writeInTrigger = null;
                          _writeInController.clear();
                        }),
                ),
              ] else ...[
                TapButton(
                  label: '提交回答',
                  small: true,
                  primary: true,
                  block: true,
                  leading: _line,
                  busy: menu.busy == -1,
                  onPressed: menu.busy != null ? null : widget.onMenuSubmit,
                ),
                if (menu.items.where((entry) => entry.writeIn).firstOrNull case final writeInItem?
                    when widget.onMenuWriteIn != null)
                  TapButton(
                    label: writeInItem.label,
                    small: true,
                    block: true,
                    leading: _line,
                    onPressed: menu.busy != null ? null : () => setState(() => _writeInTrigger = writeInItem.number),
                  ),
                if (menu.skippable && widget.onMenuSkip != null)
                  TapButton(
                    label: '跳过',
                    small: true,
                    block: true,
                    leading: _line,
                    busy: menu.busy == -3,
                    onPressed: menu.busy != null ? null : widget.onMenuSkip,
                  ),
              ],
            ],
            terminal: '在终端里答',
            onTerminal: widget.onTerminal,
          ),
        ] else ...[
          if (_writeInTrigger != null) ...[
            AddonField(
              key: _writeInField,
              controller: _writeInController,
              addons: widget.fieldAddons,
              label: '自定义回答',
              placeholder: '写下你的回答',
              minHeight: 38 * px,
              autofocus: !UiScale.touchOf(context),
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) => unawaited(_submitWriteIn(menu)),
            ),
            ApprovalActions(
              buttons: [
                TapButton(
                  label: '发送回答',
                  small: true,
                  primary: true,
                  block: true,
                  leading: _line,
                  busy: menu.busy != null,
                  onPressed: menu.busy != null || _writeInController.text.trim().isEmpty
                      ? null
                      : () => unawaited(_submitWriteIn(menu)),
                ),
                TapButton(
                  label: '取消',
                  small: true,
                  block: true,
                  leading: _line,
                  onPressed: menu.busy != null
                      ? null
                      : () => setState(() {
                          _writeInTrigger = null;
                          _writeInController.clear();
                        }),
                ),
              ],
              terminal: '在终端里答',
              onTerminal: widget.onTerminal,
            ),
          ] else if (menu.kind == MenuKind.approval && _splitApprovalMenu(menu) != null)
            _MenuApprovalActions(
              key: ValueKey('menu-approval:${menu.title}:${menu.detail ?? ''}'),
              agent: widget.agent,
              menu: menu,
              split: _splitApprovalMenu(menu)!,
              onMenuPick: widget.onMenuPick,
              onAllowPrefixRules: widget.onAllowPrefixRules,
              onTerminal: widget.onTerminal,
            )
          else
            ApprovalActions(
              buttons: [
                for (final item in menu.items)
                  _QuietDangerTint(
                    active: _isMenuReject(item.label),
                    child: TapButton(
                      label: item.label,
                      small: true,
                      primary: item.selected && !_isMenuReject(item.label) && !item.writeIn,
                      quietDanger: _isMenuReject(item.label),
                      block: true,
                      leading: _line,
                      busy: menu.busy == item.number,
                      onPressed: menu.busy != null
                          ? null
                          : () {
                              if (item.writeIn && widget.onMenuWriteIn != null) {
                                setState(() => _writeInTrigger = item.number);
                              } else {
                                widget.onMenuPick?.call(item.number);
                              }
                            },
                    ),
                  ),
                if (menu.skippable && widget.onMenuSkip != null)
                  TapButton(
                    label: '跳过',
                    small: true,
                    block: true,
                    leading: _line,
                    busy: menu.busy == -3,
                    onPressed: menu.busy != null ? null : widget.onMenuSkip,
                  ),
              ],
              terminal: isQuestion ? '在终端里答' : '在终端里选',
              onTerminal: widget.onTerminal,
            ),
        ],
        if (menu.error != null) ApprovalRule(text: menu.error!, failed: true),
      ],
      if (trust && widget.onTrust != null) ...[
        ApprovalActions(
          buttons: [
            TapButton(
              label: '信任这个文件夹',
              small: true,
              primary: true,
              block: true,
              leading: _line,
              busy: widget.trusting,
              icon: TapIcon.check,
              iconSize: 14 * px,
              iconStroke: 2,
              gap: 5 * px,
              onPressed: widget.trusting ? null : widget.onTrust,
            ),
          ],
          terminal: '在终端里选',
          onTerminal: widget.onTerminal,
        ),
        const ApprovalRule(text: '在此期间发送的消息将加入队列，完成选择后发出；如不信任，请在终端里选择退出，会话将结束。'),
      ],
      if (trustHooks && widget.onTrust != null) ...[
        ApprovalActions(
          buttons: [
            TapButton(
              label: '信任并继续',
              small: true,
              primary: true,
              block: true,
              leading: _line,
              busy: widget.trusting,
              icon: TapIcon.check,
              iconSize: 14 * px,
              iconStroke: 2,
              gap: 5 * px,
              onPressed: widget.trusting ? null : widget.onTrust,
            ),
          ],
          terminal: '在终端里选',
          onTerminal: widget.onTerminal,
        ),
        ApprovalRule(text: '${cliOf(widget.agent)?.hooksTrust?.rule ?? ''}在此期间发送的消息将加入队列，完成选择后发出。'),
      ],
      // 執行內核沒有建卡的畫面（未錄製的選單、Ctrl+G 展開頁、窄畫面的說明輸入列…）：照讀出的選項列成按鈕。
      if (rawOnly)
        _choicesPanel(keys)
      // 讀不到 CLI 的選單（沒有請求、不是信任的選擇、卡片上沒有列出選單）：寫「未能识别选项」，給「在终端中处理」。
      else if (widget.terminalOnly && approval == null && widget.menu == null) ...[
        const ApprovalRule(text: screenUnreadable),
        ApprovalActions(buttons: const [], terminal: '在终端中处理', onTerminal: widget.onTerminal),
      ] else if (!(approval != null && widget.onDecide != null) &&
          !(trust && widget.onTrust != null) &&
          !(trustHooks && widget.onTrust != null) &&
          widget.menu == null) ...[
        if (widget.menuReading)
          const ApprovalRule(key: ValueKey('menu-reading'), text: '正在读取选项…')
        else ...[
          const ApprovalRule(key: ValueKey('screen-unreadable'), text: screenUnreadable),
          ApprovalActions(buttons: const [], terminal: '在终端中处理', onTerminal: widget.onTerminal),
        ],
      ],
    ];
    return WaitingFrame(
      child: DefaultTextStyle.merge(
        style: body,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final (index, child) in children.indexed) ...[if (index > 0) SizedBox(height: 10 * px), child],
          ],
        ),
      ),
    );
  }

  /// 卡片上的選項（見 screen_keys.dart）。
  Widget _choicesPanel(ScreenWait screen) => ScreenChoicesPanel(
    screen: screen,
    onChoose: widget.onScreenChoose!,
    onTerminal: widget.onTerminal,
    inputHere: widget.screenInputHere,
    onTakeInput: widget.onScreenTakeInput,
  );

  /// 權限請求的按鈕：允许（主要）、本会话都允许、拒绝（淡紅）、拒绝并说明…，在终端里选放最後。
  /// 長計畫（ExitPlanMode）改為主排「批准并开始」+「提修改意见」，裸「拒绝」降級加 600ms 防誤觸武裝。
  List<Widget> _actions(BuildContext context, Approval approval) {
    final approving = widget.approving;
    final busy = approving != null;
    final explain = _explaining == approval.id;
    final decide = widget.onDecide!;
    final rule = approval.sessionRule;
    final isPlan = _isPlanApproval(approval);
    final touch = UiScale.touchOf(context);
    // `.approval-actions .button`：圖示 14、與字隔 5（CSS 像素）；觸控端熱區與視覺高 42px。
    final px = _px(context);
    final btnHeight = touch ? 42.0 : null;
    Widget button(
      String label,
      String key,
      VoidCallback onTap, {
      bool primary = false,
      bool danger = false,
      bool pressed = false,
    }) => _QuietDangerTint(
      active: danger,
      child: TapButton(
        label: label,
        small: true,
        block: true,
        height: btnHeight,
        leading: _line,
        primary: primary,
        quietDanger: danger,
        pressed: pressed,
        busy: approving == key,
        icon: primary ? TapIcon.check : null,
        iconSize: 14 * px,
        iconStroke: 2,
        gap: 5 * px,
        onPressed: busy ? null : onTap,
      ),
    );
    return [
      ApprovalActions(
        buttons: isPlan
            ? [
                button('批准并开始', 'allow', () => decide(Decision.allow), primary: true),
                button('提修改意见', 'explain-open', () => _explain(explain ? null : approval.id), pressed: explain),
                _ArmedQuietDangerButton(
                  key: ValueKey('plan-deny:${approval.id}'),
                  label: '拒绝',
                  height: btnHeight,
                  busy: approving == 'deny',
                  onPressed: busy ? null : () => decide(Decision.deny),
                ),
              ]
            : [
                button('允许', 'allow', () => decide(Decision.allow), primary: true),
                if (rule != null) button('本会话都允许', 'allowSession', () => decide(Decision.allowSession)),
                button('拒绝', 'deny', () => decide(Decision.deny), danger: true),
                // 說明欄開著時是按下的樣子（`.approval-actions .button[aria-expanded='true']`：只換底色）。終端畫面審批要 CLI 的
                // 面板支援附上說明才有（`supportsAmend`）。
                if (!approval.screen || approval.supportsAmend)
                  button('拒绝并说明…', 'explain-open', () => _explain(explain ? null : approval.id), pressed: explain),
              ],
        terminal: '在终端里选',
        onTerminal: () => decide(Decision.terminal),
      ),
      if (explain)
        DenyNote(
          key: ValueKey(approval.id),
          addons: widget.fieldAddons,
          agent: agentName(widget.agent),
          busy: busy,
          sending: approving == 'explain',
          placeholder: isPlan ? '写下计划修改意见，例如：第二步改用现有组件' : null,
          sendLabel: isPlan ? '发送修改意见' : null,
          onSend: (text) => decide(Decision.deny, message: text),
          onClose: () => _explain(null),
        ),
      if (rule != null)
        ApprovalRule(
          spans: [
            const TextSpan(text: '「本会话都允许」会在这个会话里加上：'),
            TextSpan(text: rule, style: TapText.mono(10.6786)),
            const TextSpan(text: '（不写进设置文件）'),
          ],
        ),
    ];
  }

  /// 終端畫面審批（agy 的原生確認面板）的按鈕：照畫面原文列出每一個認得出語意的選項，按了由後端核對畫面後替你選；寫入
  /// 設定文件的那一項標明，按了先在卡片上再確認一次。面板支援附上說明時才有「拒绝并说明…」。[expandAt] 是等待區域選項裡
  /// 「查看完整命令」的位置：有時多一顆「查看完整命令」，按了展開 CLI 的命令預覽（卡片換成預覽頁的選項）。
  List<Widget> _screenActions(BuildContext context, Approval approval, {int? expandAt}) {
    final c = TapTheme.colorsOf(context);
    final approving = widget.approving;
    final busy = approving != null;
    final canOperate = !busy && widget.screenInputHere;
    final explain = _explaining == approval.id;
    final decide = widget.onDecide!;
    final touch = UiScale.touchOf(context);
    final px = _px(context);
    final btnHeight = touch ? 42.0 : null;
    final choices = [
      for (final option in approval.options)
        if (optionDecision(option) case final decision?) (option: option, decision: decision),
    ];
    // 第一個允許的選項是主要按鈕（跟「允许」一樣）。
    final primary = choices.where((choice) => choice.option.role == 'allow').firstOrNull?.option.index;
    final confirming = choices.where((choice) => choice.option.index == _confirmPersist).firstOrNull?.option;
    final rule = approval.sessionRule;
    Widget button(
      String label,
      String key,
      VoidCallback onTap, {
      bool primary = false,
      bool danger = false,
      bool pressed = false,
    }) => _QuietDangerTint(
      active: danger,
      child: TapButton(
        label: label,
        small: true,
        block: true,
        height: btnHeight,
        leading: _line,
        primary: primary,
        quietDanger: danger,
        pressed: pressed,
        busy: approving == key,
        icon: primary ? TapIcon.check : null,
        iconSize: 14 * px,
        iconStroke: 2,
        gap: 5 * px,
        onPressed: canOperate ? onTap : null,
      ),
    );
    return [
      if (!widget.screenInputHere) _TakeInputNotice(onTakeInput: widget.onScreenTakeInput),
      ApprovalActions(
        buttons: [
          for (final (:option, :decision) in choices)
            button(
              option.persist ? '${option.label}（写入设置文件）' : option.label,
              'option:${option.index}',
              option.persist
                  ? () => _holdCardGrowth(
                      context,
                      () => setState(() => _confirmPersist = _confirmPersist == option.index ? null : option.index),
                    )
                  : () => decide(decision, option: option.index),
              primary: option.index == primary,
              danger: decision == Decision.deny,
              pressed: option.persist && _confirmPersist == option.index,
            ),
          if (approval.supportsAmend)
            button('拒绝并说明…', 'explain-open', () => _explain(explain ? null : approval.id), pressed: explain),
          if (expandAt != null && widget.screen != null)
            _ExpandButton(
              screen: widget.screen!,
              index: expandAt,
              enabled: canOperate,
              onChoose: widget.onScreenChoose!,
            ),
        ],
        terminal: '在终端里选',
        onTerminal: () => decide(Decision.terminal),
      ),
      if (confirming != null)
        Container(
          key: ValueKey('persist:${approval.id}:${confirming.index}'),
          padding: EdgeInsets.fromLTRB(10 * px, 8 * px, 10 * px, 8 * px),
          decoration: BoxDecoration(
            color: mix(c.warning, 0.08, c.surface, space: MixSpace.oklab),
            borderRadius: BorderRadius.circular(TapSizes.radiusMd * px),
            border: Border.all(
              color: mix(c.warning, 0.3, c.border, space: MixSpace.oklab),
              width: px,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8 * px,
            children: [
              Text(
                persistNotice(confirming, agentName(widget.agent), sandbox: approval.sandboxBypass),
                style: TapText.sans(11.6071, height: 11.6071 * _line, color: c.fg),
              ),
              Wrap(
                spacing: 8 * px,
                runSpacing: 6 * px,
                children: [
                  TapButton(
                    label: '确认写入设置文件',
                    small: true,
                    primary: true,
                    height: btnHeight,
                    leading: _line,
                    busy: approving == 'option:${confirming.index}',
                    // 寫入設定的也可能是拒絕（「No, and always deny … (Persist …)」）：照選項的語意交回。
                    onPressed: !canOperate
                        ? null
                        : () => decide(optionDecision(confirming)!, option: confirming.index, persist: true),
                  ),
                  TapButton(
                    label: '取消',
                    small: true,
                    height: btnHeight,
                    leading: _line,
                    onPressed: busy
                        ? null
                        : () => _holdCardGrowth(context, () => setState(() => _confirmPersist = null)),
                  ),
                ],
              ),
            ],
          ),
        ),
      if (explain)
        DenyNote(
          key: ValueKey(approval.id),
          addons: widget.fieldAddons,
          agent: agentName(widget.agent),
          busy: !canOperate,
          sending: approving == 'explain',
          onSend: (text) => decide(Decision.deny, message: text),
          onClose: () => _explain(null),
        ),
      if (rule != null && choices.any((choice) => choice.decision == Decision.allowSession))
        ApprovalRule(
          spans: [
            const TextSpan(text: '在本会话始终允许的选项会在这个会话里加上：'),
            TextSpan(text: rule, style: TapText.mono(10.6786)),
            TextSpan(text: sessionRuleTail(approval.sandboxBypass)),
          ],
        ),
    ];
  }
}

/// 會話頁與團隊頁共用；區分內容不全與無法核對字元。Ctrl+G 只展開 CLI 預覽。[expand]：卡片上有「查看完整命令」（會話頁照
/// 等待區域的選項給），展開預覽的提示指到這顆按鈕，不叫你到終端去按。
Widget? screenDetailHint(Approval approval, {bool expand = false}) {
  if (approval.questions.isNotEmpty) return null;
  final tool = approval.tool.toLowerCase();
  if (!approval.screen) {
    if (!approval.truncated) return null;
    final isCommand = approval.detailKind == 'command' || tool == 'bash' || tool == 'command';
    return isCommand
        ? const ApprovalRule(text: '仅显示部分内容，允许前请在终端中核对完整内容。', warning: true)
        : const ApprovalRule(text: '仅显示部分内容，完整内容请在终端中查看。');
  }
  // 不是檔案類就當成命令：執行內核日後多了別的命令類分類，也不會漏掉提示。
  final file = approval.detailKind == 'diff' || tool == 'edit' || tool == 'create file' || tool == 'file access';
  if (!file) {
    if (approval.commandWarning == 'whitespace') {
      return const ApprovalRule(text: '无法确认命令中的空白或换行。请在允许前核对。', warning: true);
    }
    if (approval.commandWarning == 'control') {
      return const ApprovalRule(text: '命令含有无法核对的字符。页面和终端均可能不显示原始内容。', warning: true);
    }
    if (expand) {
      return approval.truncated
          ? const ApprovalRule(text: '终端仅显示部分内容，允许前请点击「查看完整命令」核对', warning: true)
          : const ApprovalRule(text: '可点击「查看完整命令」展开命令预览');
    }
    return approval.truncated
        ? const ApprovalRule(text: '终端仅显示部分内容，允许前请在终端按 Ctrl+G 展开命令预览', warning: true)
        : const ApprovalRule(text: '可在终端按 Ctrl+G 展开命令预览');
  }
  if (!approval.truncated) return null;
  return const ApprovalRule(text: '终端仅显示部分内容，完整内容请在终端中查看。');
}

/// 結構化的命令審批卡上的「查看完整命令」：送出等待區域選項裡的展開操作（agy 的 Ctrl+G），卡片換成預覽頁的選項。失敗時
/// 按鈕下方不另寫原因：畫面已變時卡片本身會換成最新的一份。
class _ExpandButton extends StatefulWidget {
  const _ExpandButton({required this.screen, required this.index, required this.enabled, required this.onChoose});

  final ScreenWait screen;
  final int index;
  final bool enabled;
  final ScreenChoiceSend onChoose;

  @override
  State<_ExpandButton> createState() => _ExpandButtonState();
}

class _ExpandButtonState extends State<_ExpandButton> {
  var _busy = false;

  @override
  Widget build(BuildContext context) => TapButton(
    key: const ValueKey('screen-expand'),
    label: '查看完整命令',
    small: true,
    block: true,
    leading: _line,
    busy: _busy,
    onPressed: !widget.enabled || _busy
        ? null
        : () async {
            setState(() => _busy = true);
            await widget.onChoose(widget.screen, widget.index);
            if (mounted) setState(() => _busy = false);
          },
  );
}

/// 寫入設定文件的選項按下後、確認框裡的說明：允許的寫「不再询问」，拒絕的寫「直接拒绝」。[sandbox]：沙箱外執行的
/// 請求，寫入的規則也放行之後同前綴的沙箱外執行（agy 1.5.26 實錄），寫明「包括在沙箱外执行」。
String persistNotice(ApprovalOption option, String agent, {bool sandbox = false}) =>
    optionDecision(option) == Decision.deny
    ? '选择「${option.label}」会把这条规则写入 $agent 的设置文件，之后的会话遇到同类操作将直接拒绝。请确认是否写入。'
    : sandbox
    ? '选择「${option.label}」会把这条规则写入 $agent 的设置文件，之后的会话遇到同类操作（包括在沙箱外执行）将不再询问。请确认是否写入。'
    : '选择「${option.label}」会把这条规则写入 $agent 的设置文件，之后的会话遇到同类操作将不再询问。请确认是否写入。';

/// 「本会话始终允许」那一行的結尾：沙箱外執行的請求也放行之後同前綴的沙箱外執行。
String sessionRuleTail(bool sandbox) => sandbox ? '（包括在沙箱外执行，不写进设置文件）' : '（不写进设置文件）';

/// 作答失敗的原因（紅字，跟 [ApprovalRule] 的失敗樣子一樣），後面接可以接著做的事（「进入终端」「切换到这台」）。
class _NoticeRow extends StatelessWidget {
  const _NoticeRow({required this.notice});

  final ApprovalNotice notice;

  @override
  Widget build(BuildContext context) {
    final action = notice.action;
    final onAction = notice.onAction;
    return Semantics(
      liveRegion: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 6 * _px(context),
        children: [
          ApprovalRule(text: notice.text, failed: true),
          if (action != null && onAction != null)
            TapButton(label: action, small: true, leading: _line, onPressed: onAction),
        ],
      ),
    );
  }
}

/// 提問卡上「提问前的说明」讀不到的原因是少了交出說明的 hook：重新連接（[scheduled] 是已經排定了）。對應網頁端
/// Conversation.tsx 的 AskLeadHook。
typedef AskLeadHook = ({bool scheduled, VoidCallback onReconnect});

/// 提問卡上的提問前說明（網頁端 Conversation 的 `askLead`）：[text] 是 null 時讀不到，寫出原因、給「到终端查看」；
/// [markdown] 是 CLI 交來的原文（照回覆的樣子畫），不然是從終端讀的純文字；[hook] 見 [AskLeadHook]。
typedef AskLeadCard = ({String? text, bool markdown, AskLeadHook? hook});

bool _isMenuReject(String label) {
  final lower = label.trim().toLowerCase();
  return lower.startsWith('拒绝') ||
      lower.startsWith('本会话始终拒绝') ||
      lower.startsWith('永久拒绝') ||
      lower == 'no, cancel' ||
      lower.startsWith('no, reject') ||
      lower.startsWith('no, deny') ||
      lower.startsWith('no, and always deny') ||
      lower == 'no, exit' ||
      lower == 'deny' ||
      lower == 'reject';
}

typedef _MenuOption = ({int number, String label, bool selected, bool? checked, bool writeIn});

typedef _SplitApprovalMenu = ({_MenuOption approveOnce, _MenuOption deny, List<_MenuOption> remember});

bool _isRememberAllowLabel(String label) {
  final lower = label.trim().toLowerCase();
  return label.contains('始终允许') ||
      label.contains('永久允许') ||
      label.contains('始终授权') ||
      label.contains('永久授权') ||
      lower.contains('always allow') ||
      lower.contains('always grant');
}

/// 將 CLI 原生審批選單歸類為「單次允許」「拒絕」與「記住規則」三層，避免超長規則按鈕把底部按鈕列撐得失衡。
_SplitApprovalMenu? _splitApprovalMenu(WaitingMenu menu) {
  _MenuOption? approveOnce;
  _MenuOption? deny;
  final remember = <_MenuOption>[];
  for (final item in menu.items) {
    if (item.writeIn) return null;
    if (_isMenuReject(item.label)) {
      if (deny != null) return null;
      deny = item;
    } else if (_isRememberAllowLabel(item.label)) {
      remember.add(item);
    } else {
      if (approveOnce != null) return null;
      approveOnce = item;
    }
  }
  if (approveOnce == null || deny == null) return null;
  return (approveOnce: approveOnce, deny: deny, remember: remember);
}

String _compactScopeChipLabel(String ruleOrLabel) {
  final trimmed = ruleOrLabel.trim();
  if (trimmed.startsWith('command(') && trimmed.endsWith(')')) {
    return trimmed.substring('command('.length, trimmed.length - 1);
  }
  return trimmed;
}

String _compactNativeRememberLabel(String label, {required bool hasPrefixChoices}) {
  if (label.contains('本会话')) return '仅本会话';
  if (label.contains('永久')) return hasPrefixChoices ? '仅此完整命令' : '永久记住';
  return '始终记住';
}

enum _ScopeMode { once, prefix, native, custom }

/// CLI 原生審批選單的統一分層決策台：
/// - 上層（有進階範圍時顯示）：精簡的「授权范围」輕量膠囊列（仅本次 / 智慧前缀 / 原生记住 / 自定义前缀）。
/// - 下層（核心決策列）：PC 與手機皆保持最協調的 2 顆核心按鈕（主按鈕＋拒绝）＋ 在终端里选。
class _MenuApprovalActions extends StatefulWidget {
  const _MenuApprovalActions({
    super.key,
    required this.agent,
    required this.menu,
    required this.split,
    required this.onMenuPick,
    required this.onAllowPrefixRules,
    required this.onTerminal,
  });

  final String agent;
  final WaitingMenu menu;
  final _SplitApprovalMenu split;
  final ValueChanged<int>? onMenuPick;
  final Future<String?> Function(List<String> rules, int approveItemNumber)? onAllowPrefixRules;
  final VoidCallback onTerminal;

  @override
  State<_MenuApprovalActions> createState() => _MenuApprovalActionsState();
}

class _MenuApprovalActionsState extends State<_MenuApprovalActions> {
  late final bool _supportsPrefix =
      widget.agent == 'agy' &&
      widget.onAllowPrefixRules != null &&
      widget.menu.detailKind == 'command' &&
      (widget.menu.detail ?? '').trim().isNotEmpty;

  late final AgyCommandAnalysis _analysis = _supportsPrefix
      ? agyCommandRuleSuggestions(widget.menu.detail!)
      : const AgyCommandAnalysis(suggestions: [], needsExactOrRegex: false, risky: false);

  final _customController = TextEditingController();
  final _customFocus = FocusNode();
  var _mode = _ScopeMode.once;
  var _prefixIndex = 0;
  int? _nativeNumber;
  var _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    if (_analysis.suggestions.isNotEmpty) {
      _customController.text = _analysis.suggestions.first.rules.join('\n');
    }
    _customController.addListener(() {
      if (_error != null) {
        setState(() => _error = null);
      } else {
        setState(() {});
      }
    });
    _customFocus.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _customController.dispose();
    _customFocus.dispose();
    super.dispose();
  }

  List<String> _parsedCustomRules() => [
    for (final raw in _customController.text.split('\n'))
      if (raw.trim().isNotEmpty) normalizeAgyRule(raw, asCommandIfBare: true),
  ];

  Future<void> _applyRules(List<String> rules) async {
    final apply = widget.onAllowPrefixRules;
    if (apply == null || _saving || widget.menu.busy != null) return;
    final clean = [
      for (final r in rules)
        if (r.trim().isNotEmpty) normalizeAgyRule(r, asCommandIfBare: true),
    ];
    if (clean.isEmpty) {
      setState(() => _error = '请输入至少一条权限规则。');
      return;
    }
    final invalid = clean.where((r) => !isValidAgyRule(r)).firstOrNull;
    if (invalid != null) {
      setState(() => _error = '规则「$invalid」格式有误，请使用 command(前缀) 格式。');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    final failure = await apply(clean, widget.split.approveOnce.number);
    if (!mounted) return;
    setState(() {
      _saving = false;
      _error = failure;
    });
  }

  void _runPrimary() {
    if (_saving || widget.menu.busy != null) return;
    switch (_mode) {
      case _ScopeMode.once:
        widget.onMenuPick?.call(widget.split.approveOnce.number);
      case _ScopeMode.prefix:
        final chosen = _analysis.suggestions[_prefixIndex];
        unawaited(_applyRules(chosen.rules));
      case _ScopeMode.custom:
        unawaited(_applyRules(_parsedCustomRules()));
      case _ScopeMode.native:
        if (_nativeNumber != null) widget.onMenuPick?.call(_nativeNumber!);
    }
  }

  String _primaryLabel() => switch (_mode) {
    _ScopeMode.once => widget.split.approveOnce.label,
    _ScopeMode.prefix || _ScopeMode.custom => _saving ? '正在保存…' : '保存规则并运行',
    _ScopeMode.native => () {
      final item = widget.split.remember.where((e) => e.number == _nativeNumber).firstOrNull;
      if (item == null) return widget.split.approveOnce.label;
      return item.label.contains('本会话') ? '本会话允许并运行' : '永久允许并运行';
    }(),
  };

  String _scopeHint() => switch (_mode) {
    _ScopeMode.once => '仅批准本次操作',
    _ScopeMode.prefix => () {
      final rules = _analysis.suggestions[_prefixIndex].rules;
      final preview = rules.length == 1 ? rules.first : '${rules.length} 条前缀规则';
      return '写入 $preview 至 settings.json（新会话或重连生效）';
    }(),
    _ScopeMode.custom =>
      _analysis.needsExactOrRegex
          ? '含指令替换语法，Antigravity 仅接受完整匹配或 command(regex:…) 规则'
          : '每行一条，写入 ~/.gemini/antigravity-cli/settings.json（新会话或重连生效）',
    _ScopeMode.native => () {
      final item = widget.split.remember.where((e) => e.number == _nativeNumber).firstOrNull;
      return item?.label ?? '';
    }(),
  };

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = _px(context);
    final busy = _saving || widget.menu.busy != null;
    final hasScopeChoices = _supportsPrefix || widget.split.remember.isNotEmpty;
    final primaryDisabled = busy || (_mode == _ScopeMode.custom && _parsedCustomRules().isEmpty);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10 * px,
      children: [
        if (hasScopeChoices)
          Container(
            padding: EdgeInsets.fromLTRB(10 * px, 8 * px, 10 * px, 9 * px),
            decoration: BoxDecoration(
              color: c.muted.withValues(alpha: 0.45),
              borderRadius: BorderRadius.circular(TapSizes.radiusMd * px),
              border: Border.all(color: c.border.withValues(alpha: 0.85), width: px),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 7 * px,
              children: [
                Row(
                  spacing: 5 * px,
                  children: [
                    TapIconView(TapIcon.shieldCheck, size: 12 * px, color: c.mutedFg),
                    Text(
                      '授权范围',
                      style: TapText.sans(10.6786, height: 15, weight: FontWeight.w600, color: c.fg2),
                    ),
                    const Spacer(),
                    Text(
                      switch (_mode) {
                        _ScopeMode.once => '单次',
                        _ScopeMode.prefix || _ScopeMode.custom => '全局前缀',
                        _ScopeMode.native => 'CLI 原生',
                      },
                      style: TapText.sans(
                        10.2143,
                        height: 14,
                        weight: FontWeight.w500,
                        color: _mode == _ScopeMode.once ? c.mutedFg : c.brand,
                      ),
                    ),
                  ],
                ),
                Wrap(
                  spacing: 6 * px,
                  runSpacing: 6 * px,
                  children: [
                    _ScopeChip(
                      label: '仅本次',
                      active: _mode == _ScopeMode.once,
                      disabled: busy,
                      onTap: () => _holdCardGrowth(
                        context,
                        () => setState(() {
                          _mode = _ScopeMode.once;
                          _error = null;
                        }),
                      ),
                    ),
                    for (final (idx, item) in _analysis.suggestions.indexed)
                      _ScopeChip(
                        label: _compactScopeChipLabel(item.label),
                        mono: item.label.startsWith('command('),
                        active: _mode == _ScopeMode.prefix && _prefixIndex == idx,
                        disabled: busy,
                        onTap: () => _holdCardGrowth(
                          context,
                          () => setState(() {
                            _mode = _ScopeMode.prefix;
                            _prefixIndex = idx;
                            _customController.text = item.rules.join('\n');
                            _error = null;
                          }),
                        ),
                      ),
                    for (final item in widget.split.remember)
                      _ScopeChip(
                        label: _compactNativeRememberLabel(
                          item.label,
                          hasPrefixChoices: _analysis.suggestions.isNotEmpty,
                        ),
                        active: _mode == _ScopeMode.native && _nativeNumber == item.number,
                        disabled: busy,
                        onTap: () => _holdCardGrowth(
                          context,
                          () => setState(() {
                            _mode = _ScopeMode.native;
                            _nativeNumber = item.number;
                            _error = null;
                          }),
                        ),
                      ),
                    if (_supportsPrefix)
                      _ScopeChip(
                        label: '自定义前缀',
                        active: _mode == _ScopeMode.custom,
                        disabled: busy,
                        onTap: () => _holdCardGrowth(
                          context,
                          () => setState(() {
                            _mode = _ScopeMode.custom;
                            _error = null;
                          }),
                        ),
                      ),
                  ],
                ),
                if (_mode == _ScopeMode.custom)
                  Container(
                    padding: EdgeInsets.symmetric(horizontal: 9 * px, vertical: 6 * px),
                    decoration: BoxDecoration(
                      color: c.bg,
                      borderRadius: BorderRadius.circular(TapSizes.radiusSm * px),
                      border: Border.all(
                        color: _customFocus.hasFocus ? c.brand.withValues(alpha: 0.45) : c.border,
                        width: px,
                      ),
                    ),
                    child: CupertinoTextField(
                      cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                      controller: _customController,
                      focusNode: _customFocus,
                      decoration: null,
                      padding: EdgeInsets.zero,
                      minLines: 1,
                      maxLines: 3,
                      style: TapText.mono(11.1429, height: 16.5, color: c.fg),
                      placeholder: '如 command(cargo test) 或直接输入 cargo test',
                      placeholderStyle: TapText.mono(11.1429, height: 16.5, color: c.mutedFg),
                      cursorColor: c.brand,
                      autocorrect: false,
                      enableSuggestions: false,
                      textCapitalization: TextCapitalization.none,
                    ),
                  ),
                if (_mode != _ScopeMode.once)
                  Text(
                    _scopeHint(),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(
                      10.2143,
                      height: 14.8,
                      color: _mode == _ScopeMode.custom && _analysis.needsExactOrRegex ? c.warning : c.mutedFg,
                    ),
                  ),
              ],
            ),
          ),
        if (_error != null && _error!.isNotEmpty) ApprovalRule(text: _error!, failed: true),
        ApprovalActions(
          buttons: [
            TapButton(
              label: _primaryLabel(),
              small: true,
              primary: true,
              block: true,
              leading: _line,
              icon: _mode == _ScopeMode.prefix || _mode == _ScopeMode.custom ? TapIcon.shieldCheck : TapIcon.check,
              iconSize: 13.5 * px,
              iconStroke: 2,
              gap: 5 * px,
              busy:
                  _saving ||
                  widget.menu.busy == widget.split.approveOnce.number ||
                  (_nativeNumber != null && widget.menu.busy == _nativeNumber),
              onPressed: primaryDisabled ? null : _runPrimary,
            ),
            _QuietDangerTint(
              active: true,
              child: TapButton(
                label: widget.split.deny.label,
                small: true,
                quietDanger: true,
                block: true,
                leading: _line,
                busy: widget.menu.busy == widget.split.deny.number,
                onPressed: busy ? null : () => widget.onMenuPick?.call(widget.split.deny.number),
              ),
            ),
          ],
          terminal: '在终端里选',
          onTerminal: widget.onTerminal,
        ),
      ],
    );
  }
}

class _ScopeChip extends StatelessWidget {
  const _ScopeChip({
    required this.label,
    required this.active,
    required this.disabled,
    required this.onTap,
    this.mono = false,
  });

  final String label;
  final bool active;
  final bool disabled;
  final bool mono;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final px = _px(context);
    return TouchHitPad(
      enabled: touch,
      minWidth: 40,
      minHeight: 38,
      child: FocusTap(
        onTap: disabled ? null : onTap,
        radius: TapSizes.radiusSm * px,
        unit: px,
        child: Semantics(
          button: true,
          selected: active,
          enabled: !disabled,
          label: label,
          excludeSemantics: true,
          child: NoSelectTap(
            behavior: HitTestBehavior.opaque,
            onTap: disabled ? null : onTap,
            child: AnimatedContainer(
              duration: TapMotion.fast,
              constraints: BoxConstraints(minHeight: touch ? 32 : 0),
              padding: EdgeInsets.symmetric(horizontal: (touch ? 10.0 : 8.5) * px, vertical: (touch ? 6.0 : 4.0) * px),
              decoration: BoxDecoration(
                color: active ? c.brandSoft : c.bg,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * px),
                border: Border.all(color: active ? c.brand.withValues(alpha: 0.45) : c.border, width: px),
              ),
              child: Text(
                label,
                style: mono
                    ? TapText.mono(
                        10.6786,
                        height: 15,
                        weight: active ? FontWeight.w600 : FontWeight.w500,
                        color: active ? c.brand : c.fg2,
                      )
                    : TapText.sans(
                        10.6786,
                        height: 15,
                        weight: active ? FontWeight.w600 : FontWeight.w500,
                        color: active ? c.brand : c.fg2,
                      ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 等你的卡片上列出的 CLI 選單（網頁端 Conversation.tsx 的 WaitingMenu）。
class WaitingMenu {
  const WaitingMenu({
    required this.title,
    required this.items,
    this.subtitle,
    this.detail,
    this.detailKind,
    this.kind = MenuKind.menu,
    this.multiSelect = false,
    this.skippable = false,
    this.textInput = false,
    this.busy,
    this.error,
  });

  final String title;
  final String? subtitle;
  final String? detail;
  final String? detailKind;
  final MenuKind kind;
  final bool multiSelect;
  final bool skippable;
  final bool textInput;
  final List<({int number, String label, bool selected, bool? checked, bool writeIn})> items;

  /// 正在替你選的那一項。
  final int? busy;
  final String? error;
}

/// 按鈕與最後的「在终端里选」（`.approval-actions`，上面多留 2）。照對話區的寬換排法（`@container (max-width: 540px)`）：
/// - 窄的（手機）：按鈕撐滿寬度、兩個一列（單數時最後一個獨佔一列），字比半列寬的按鈕（CLI 選單的長選項）自己一列；
///   「在终端里选」獨佔最後一列靠右。
/// - 寬的（電腦）：照字寬的小按鈕排成一列（`min-width: fit-content`，不超過整列，放不下才換列），「在终端里选」接在同一列
///   靠右（`margin-left: auto`）。外面沒有對話區時（單獨畫的卡片）照窄的排。團隊頁的審批卡也用它（團隊頁給 [ChatPane]）。
class ApprovalActions extends StatelessWidget {
  const ApprovalActions({super.key, required this.buttons, required this.terminal, required this.onTerminal});

  final List<Widget> buttons;

  /// 「在终端里选」「在终端里答」。
  final String terminal;
  final VoidCallback onTerminal;

  @override
  Widget build(BuildContext context) {
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    final pane = ChatPane.widthOf(context);
    final wide = pane != null && pane > 540;
    final c = TapTheme.colorsOf(context);
    // `.text-button` 至少 `--hit` 高：觸控 42、滑鼠 32（跟著介面大小，照觸控的數寫）；次要連結採 link 色與主按鈕拉開主次。
    final link = TapTextButton(
      label: terminal,
      size: 11.6071,
      lineHeight: _line,
      fill: !wide,
      height: touch ? 42 : 32 * 13 / 14,
      color: c.link,
      downFill: c.link.withValues(alpha: 0.10),
      onPressed: onTerminal,
    );
    // 卡片說明可以複製，操作列的文字不能成為對話選取的端點；選完後整列可能移除。
    return SelectionContainer.disabled(
      child: Padding(
        padding: EdgeInsets.only(top: 2 * px),
        child: wide
            ? _FlexRows(wide: true, gap: 8 * px, children: [...buttons, link])
            : Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (buttons.isNotEmpty) ...[_FlexRows(gap: 8 * px, children: buttons), SizedBox(height: 6 * px)],
                  link,
                ],
              ),
      ),
    );
  }
}

/// 照網頁端的 `.approval-actions` 排按鈕（`flex-wrap: wrap`、`gap: 8px`、上下置中），一列放不下就換列：
/// - 窄的（[wide] 為假，`@container (max-width: 540px)` 的每顆 `flex: 1 1 calc(50% - 4px)`）：基準寬是半列，字比半列寬的照字
///   的寬（`min-width: fit-content`），同一列的平分剩下的寬；比整列還寬的撐滿一列、字在按鈕裡換行，避免超出卡片。
/// - 寬的：每顆照字的寬（不超過整列），不平分；最後一個（「在终端里选」）推到它那一列的最右邊（`margin-left: auto`）。
class _FlexRows extends MultiChildRenderObjectWidget {
  const _FlexRows({required super.children, this.wide = false, this.gap = 8});

  final bool wide;
  final double gap;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderFlexRows(wide, gap);

  @override
  void updateRenderObject(BuildContext context, _RenderFlexRows renderObject) => renderObject
    ..wide = wide
    ..gap = gap;
}

class _FlexRowsData extends ContainerBoxParentData<RenderBox> {}

class _RenderFlexRows extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _FlexRowsData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _FlexRowsData> {
  _RenderFlexRows(this._wide, this._gap);

  bool _wide;
  set wide(bool value) {
    if (value == _wide) return;
    _wide = value;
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
    if (child.parentData is! _FlexRowsData) child.parentData = _FlexRowsData();
  }

  /// 每一列的按鈕與各自分到的寬（寬度沒有上限時照字的寬，不平分）。
  List<List<(RenderBox, double)>> _lines(double width) {
    final basis = _wide ? 0.0 : (width - _gap) / 2;
    final lines = <List<(RenderBox, double)>>[];
    var used = 0.0;
    for (var child = firstChild; child != null; child = childAfter(child)) {
      final natural = child.getMaxIntrinsicWidth(double.infinity);
      final size = width.isFinite ? math.min(width, math.max(basis, natural)) : natural;
      if (lines.isEmpty || used + _gap + size > width + 0.01) {
        lines.add([(child, size)]);
        used = size;
      } else {
        lines.last.add((child, size));
        used += _gap + size;
      }
    }
    if (!width.isFinite || _wide) return lines;
    double taken(List<(RenderBox, double)> line) =>
        line.fold(0.0, (sum, item) => sum + item.$2) + _gap * (line.length - 1);
    // 同一列平分剩下的寬（flex-grow 都是 1）。
    return [
      for (final line in lines) [for (final (child, size) in line) (child, size + (width - taken(line)) / line.length)],
    ];
  }

  Size _layout(BoxConstraints constraints, {required bool dry}) {
    final width = constraints.maxWidth;
    var y = 0.0;
    var widest = 0.0;
    for (final (index, line) in _lines(width).indexed) {
      if (index > 0) y += _gap;
      final sizes = [
        for (final (child, share) in line)
          dry
              ? child.getDryLayout(BoxConstraints.tightFor(width: share))
              : (child..layout(BoxConstraints.tightFor(width: share), parentUsesSize: true)).size,
      ];
      final height = sizes.fold(0.0, (most, size) => math.max(most, size.height));
      var x = 0.0;
      for (final (at, (child, share)) in line.indexed) {
        // 寬的排法：最後一個推到最右邊；每一顆在這一列裡上下置中（`align-items: center`）。窄的照舊貼著上緣。
        final left = _wide && child == lastChild && width.isFinite ? math.max(x, width - share) : x;
        final top = _wide ? (height - sizes[at].height) / 2 : 0.0;
        if (!dry) (child.parentData! as _FlexRowsData).offset = Offset(left, y + top);
        x = left + share + _gap;
      }
      if (x - _gap > widest) widest = x - _gap;
      y += height;
    }
    return constraints.constrain(Size(width.isFinite ? width : widest, y));
  }

  @override
  void performLayout() => size = _layout(constraints, dry: false);

  @override
  Size computeDryLayout(BoxConstraints constraints) => _layout(constraints, dry: true);

  @override
  double computeMinIntrinsicWidth(double height) {
    var widest = 0.0;
    for (var child = firstChild; child != null; child = childAfter(child)) {
      final width = child.getMinIntrinsicWidth(height);
      if (width > widest) widest = width;
    }
    return widest;
  }

  @override
  double computeMaxIntrinsicWidth(double height) {
    var total = 0.0;
    for (var child = firstChild; child != null; child = childAfter(child)) {
      total += child.getMaxIntrinsicWidth(height) + (child == firstChild ? 0 : _gap);
    }
    return total;
  }

  @override
  double computeMinIntrinsicHeight(double width) => _layout(BoxConstraints(maxWidth: width), dry: true).height;

  @override
  double computeMaxIntrinsicHeight(double width) => computeMinIntrinsicHeight(width);

  @override
  void paint(PaintingContext context, Offset offset) => defaultPaint(context, offset);

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);
}

/// 請求那一行（`.approval-tool > span`）：工具的動詞（「运行」），隔 6（`code` 的 margin-left）接等寬的摘要；命令照
/// 語法上色（命令名加粗、旗標與關鍵字是強調色、字串是成功色…，見 ui/shell_text.dart）。
class _ToolLine extends StatelessWidget {
  const _ToolLine({required this.tool, required this.summary});

  final String tool;
  final String summary;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = _px(context);
    return Text.rich(
      TextSpan(
        children: [
          WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: Container(
              padding: EdgeInsets.symmetric(horizontal: 6 * px, vertical: 1.5 * px),
              decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusXs * px)),
              child: Text(
                toolLabel(tool),
                style: TapText.sans(10.6786, height: 14, weight: FontWeight.w600, color: c.fg2),
              ),
            ),
          ),
          if (summary.isNotEmpty) ...[
            WidgetSpan(child: SizedBox(width: 7 * px)),
            TextSpan(
              style: TapText.mono(11.6071, height: 11.6071 * _line, color: c.fg),
              children: tool == 'Bash' ? shellSpans(summary, c) : [TextSpan(text: summary)],
            ),
          ],
        ],
      ),
    );
  }
}

/// 請求的內容（`.approval-tool`）：「运行 npm ci」，下面是參數、命令或改動。
/// 標題右邊的原因：有命令時是 CLI 寫的說明；其他工具是「编辑 lib/a.dart」。說明就是命令本身、或下面沒有全文可看時是 null
/// （改由內容自己寫）。
String? _reasonOf(Approval approval) {
  final detail = (approval.detail ?? '').trim(), summary = approval.summary.trim();
  if (detail.isEmpty || summary.isEmpty || summaryPreviewsDetail(summary, detail)) return null;
  return approval.tool == 'Bash' ? summary : '${toolLabel(approval.tool)} $summary';
}

/// 命令的批准拆成命令本身與說明：執行內核把 CLI 寫的說明接在命令後面（「# 说明」，命令只有一行時只有這一行）。命令放在框
/// 裡、說明寫在標題右邊，不讓說明混在命令裡被當成要執行的內容。不是命令時是 null。
({String command, String? reason})? _bashOf(Approval approval) {
  if (approval.tool != 'Bash' || (approval.detailKind ?? 'command') != 'command') return null;
  final summary = approval.summary.trim(), detail = (approval.detail ?? '').trim();
  if (detail.isEmpty) return summary.isEmpty ? null : (command: summary, reason: null);
  final previews = summaryPreviewsDetail(summary, detail);
  if (detail.startsWith('# ') && summary.isNotEmpty && !previews) {
    return (command: summary, reason: detail.substring(2).trim());
  }
  final at = detail.lastIndexOf('\n\n# ');
  if (at > 0) return (command: detail.substring(0, at).trimRight(), reason: detail.substring(at + 4).trim());
  return (command: detail, reason: previews ? null : summary);
}

class _Tool extends StatelessWidget {
  const _Tool({required this.approval, this.named = true, this.command, this.onFullscreenPlan});

  final Approval approval;

  /// 要執行的命令（不含說明，見 [_bashOf]）；不是命令時是 null，照 [Approval.detail] 畫。
  final String? command;

  /// 先寫一行工具與摘要；標題右邊已經寫了時不重複。
  final bool named;
  final VoidCallback? onFullscreenPlan;

  @override
  Widget build(BuildContext context) {
    final detail = command ?? approval.detail;
    final kind = command != null ? 'command' : approval.detailKind ?? (approval.tool == 'Bash' ? 'command' : 'diff');
    final isPlan = _isPlanApproval(approval);
    // `.approval-tool`：一段一段隔 6（CSS 像素）。
    final gap = SizedBox(height: 6 * _px(context));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (named) _ToolLine(tool: approval.tool, summary: approval.summary),
        if (approval.fields.isNotEmpty) ...[
          if (named) gap,
          ApprovalFields(approval.fields, warning: approval.sandboxBypass),
        ],
        if (detail != null && detail.isNotEmpty) ...[
          if (named || approval.fields.isNotEmpty) gap,
          ApprovalDetail(
            kind: kind,
            text: detail,
            boundedCommand: approval.screenFingerprint != null && kind == 'command',
            live: isPlan,
            onFullscreen: isPlan ? onFullscreenPlan : null,
          ),
        ],
      ],
    );
  }
}

/// 只有終端提醒時 CLI 正在做的那一步（網頁端卡片裡 `open` 的 `.approval-tool`）：「运行 npm ci」；命令有好幾行（跟摘要
/// 不一樣）時下面是整段命令，終端的底。
class _OpenTool extends StatelessWidget {
  const _OpenTool({required this.step});

  final ToolStep step;

  @override
  Widget build(BuildContext context) {
    final detail = step.detail;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _ToolLine(tool: step.name, summary: step.summary),
        if (step.name == 'Bash' && detail != null && detail.isNotEmpty && detail != step.summary) ...[
          SizedBox(height: 6 * _px(context)),
          ApprovalDetail(kind: 'command', text: detail),
        ],
      ],
    );
  }
}

/// 參數（`.approval-fields`）：名稱一欄、值一欄（等寬，照原樣換行）。
class ApprovalFields extends StatelessWidget {
  const ApprovalFields(this.fields, {super.key, this.warning = false});

  final List<({String name, String value})> fields;

  /// 要先留意的參數（沙箱外執行的「执行环境」）：琥珀色薄染的底與框、琥珀色的字（狀態色：在等你、要留意）。
  final bool warning;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = _px(context);
    final amber = mix(c.warning, 0.8, c.fg, space: MixSpace.oklab);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 10 * px, vertical: 8 * px),
      decoration: BoxDecoration(
        color: warning ? mix(c.warning, 0.08, c.surface, space: MixSpace.oklab) : c.surface,
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * px),
        border: Border.all(
          color: warning ? mix(c.warning, 0.3, c.border, space: MixSpace.oklab) : c.border,
          width: px,
        ),
      ),
      child: Table(
        columnWidths: const {0: IntrinsicColumnWidth(), 1: FlexColumnWidth()},
        children: [
          for (final (index, field) in fields.indexed)
            TableRow(
              children: [
                Padding(
                  padding: EdgeInsets.only(right: 12 * px, bottom: index < fields.length - 1 ? 4 * px : 0),
                  child: Text(
                    field.name,
                    style: TapText.sans(
                      11.1429,
                      height: 11.6071 * _line,
                      weight: FontWeight.w500,
                      color: warning ? amber : c.mutedFg,
                    ),
                  ),
                ),
                Padding(
                  padding: EdgeInsets.only(bottom: index < fields.length - 1 ? 4 * px : 0),
                  child: Text(
                    field.value,
                    style: TapText.mono(11.1429, height: 11.6071 * _line, color: warning ? amber : c.fg),
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

/// 請求的詳細內容（ApprovalDetail）：命令是終端的底；改動標出加減；Markdown（計畫、子代理的指示）照正文畫；其他照原文。
class ApprovalDetail extends StatelessWidget {
  const ApprovalDetail({
    super.key,
    required this.kind,
    required this.text,
    this.boundedCommand = false,
    this.unbounded = false,
    this.live = false,
    this.onFullscreen,
  });

  final bool boundedCommand;

  /// 不限高度、框內不捲動（選項卡片：內容全部攤開，整張卡片隨對話頁捲動；對話頁從底部對齊，問句正上方的真實請求
  /// 一打開就看得到，內容再多也不會被框的上緣切掉）。
  final bool unbounded;

  /// 長計畫（ExitPlanMode）開啟 `live: true` 支援圖表、公式與表格完整呈現。
  final bool live;

  /// 頂角「全屏阅读」動作（用於長計畫全屏預覽與段落引用批注）。
  final VoidCallback? onFullscreen;

  final String kind;
  final String text;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final px = _px(context);
    final media = MediaQuery.of(context);
    final availHeight = math.max(120.0, media.size.height - media.viewInsets.bottom - media.viewPadding.top);
    if (kind == 'markdown') {
      // 計畫、子代理的指示（`.md.approval-md`）：統一走 _RelayScrollView 越界接力；長計畫開啟 live 並附頂角「全屏阅读」。
      final body = Container(
        constraints: BoxConstraints(maxHeight: math.min(260 * px, availHeight * 0.4)),
        decoration: BoxDecoration(
          color: c.bg,
          borderRadius: BorderRadius.circular(TapSizes.radiusMd * px),
          border: Border.all(color: c.border, width: px),
        ),
        child: _RelayScrollView(
          padding: EdgeInsets.fromLTRB(12 * px, onFullscreen != null ? 32 * px : 8 * px, 12 * px, 8 * px),
          child: MarkdownView(text, face: TapText.ui, fontSize: _text, lineHeight: _line, color: c.fg, live: live),
        ),
      );
      if (onFullscreen == null) return body;
      return Stack(
        children: [
          body,
          Positioned(
            top: 6 * px,
            right: 6 * px,
            child: TouchHitPad(
              enabled: touch,
              minWidth: 40,
              minHeight: 36,
              child: FocusTap(
                onTap: onFullscreen,
                radius: TapSizes.radiusPill,
                unit: px,
                child: Semantics(
                  container: true,
                  button: true,
                  label: '全屏阅读',
                  excludeSemantics: true,
                  child: NoSelectTap(
                    behavior: HitTestBehavior.opaque,
                    onTap: onFullscreen,
                    child: Container(
                      height: 24 * px,
                      padding: EdgeInsets.symmetric(horizontal: 8 * px),
                      decoration: BoxDecoration(
                        color: c.surface,
                        border: Border.all(color: c.border, width: px),
                        borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 4 * px,
                        children: [
                          TapIconView(TapIcon.maximize2, size: 12 * px, color: c.brand),
                          Text(
                            '全屏阅读',
                            style: TapText.sans(10.6786, height: 14, weight: FontWeight.w500, color: c.brand),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      );
    }
    final command = kind == 'command';
    // 命令是這張卡最要看清楚的一段：淡底細邊、字比步驟裡的大一號。
    final code = codeTones(c, dark: TapTheme.of(context).dark);
    final style = command
        ? TapText.mono(13.5 * px, height: 21 * px, color: code.codeFg)
        : TapText.mono(11.1429, height: 17.2714, color: c.fg2);
    final Widget content;
    if (kind == 'diff') {
      final numberedAdd = RegExp(r'^\s*\d+\s+\+\s');
      final numberedDel = RegExp(r'^\s*\d+\s+-\s');
      content = Text.rich(
        TextSpan(
          children: [
            for (final line in text.split('\n'))
              TextSpan(
                text: '$line\n',
                style: TextStyle(
                  color: line.startsWith('+ ') || numberedAdd.hasMatch(line)
                      ? c.success
                      : line.startsWith('- ') || numberedDel.hasMatch(line)
                      ? c.destructive
                      : c.mutedFg,
                ),
              ),
          ],
        ),
        style: style,
      );
    } else if (command) {
      content = Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // `$` 不算命令的一部分：選字、複製時不帶它。只有說明的（團隊頁的審批）不是命令，不寫。
          if (!text.startsWith('# ')) ...[
            SelectionContainer.disabled(
              child: ExcludeSemantics(
                child: Text(r'$', style: style.copyWith(color: code.hlMeta)),
              ),
            ),
            SizedBox(width: 9 * px),
          ],
          Expanded(
            child: Text.rich(TextSpan(children: shellSpans(text, code, code: true)), style: style),
          ),
        ],
      );
    } else {
      content = Text(text, style: style);
    }
    // 非 agy 的 Bash 長命令亦補 maxHeight（≤35% 剩高）與越界捲動接力，防止長指令把按鈕列頂出螢幕。
    final commandCap = math.min(boundedCommand ? 320 * px : 260 * px, availHeight * 0.35);
    return Container(
      constraints: BoxConstraints(
        maxHeight: unbounded
            ? double.infinity
            : command
            ? commandCap
            : math.min(220 * px, availHeight * 0.35),
      ),
      padding: EdgeInsets.symmetric(horizontal: 12 * px, vertical: 9 * px),
      decoration: BoxDecoration(
        color: command ? code.codeBg : sunkOf(c),
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * px),
        border: Border.all(color: command ? code.codeBorder : c.border, width: px),
      ),
      child: unbounded
          ? content
          : _RelayScrollView(scrollKey: boundedCommand ? const ValueKey('agy-command-scroll') : null, child: content),
    );
  }
}

/// 卡片底下的小字（`.approval-rule`）。團隊頁的審批卡（pages/team/team_approval_card.dart）也用它。
class ApprovalRule extends StatelessWidget {
  const ApprovalRule({super.key, this.text, this.spans, this.failed = false, this.warning = false});

  final String? text;
  final List<InlineSpan>? spans;

  /// 沒選成的原因（`.approval-rule.is-failed`）：紅字。
  final bool failed;

  /// 要先留意的提醒（琥珀色、警示三角）：例如終端只顯示了部分命令。
  final bool warning;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = _px(context);
    final fg = failed
        ? c.destructive
        : warning
        ? mix(c.warning, 0.8, c.fg, space: MixSpace.oklab)
        : c.mutedFg;
    final icon = failed
        ? TapIcon.circleAlert
        : warning
        ? TapIcon.triangleAlert
        : TapIcon.info;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: EdgeInsets.only(top: 2.5 * px),
          child: TapIconView(icon, size: 12 * px, color: warning ? c.warning : fg),
        ),
        SizedBox(width: 6 * px),
        Expanded(
          child: Text.rich(
            TextSpan(text: text, children: spans),
            style: TapText.sans(11.1429, height: 11.1429 * _line, color: fg),
          ),
        ),
      ],
    );
  }
}

/// 信任資料夾的說明（`.approval-trust`）：資料夾的路徑與一段話。
class _Trust extends StatelessWidget {
  const _Trust({this.path, required this.text});

  final String? path;
  final String text;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    // 路徑是 12.5×縮放的等寬字（`.approval-trust code`），說明照卡片的字（13×縮放、行高 1.55）、淡一點；兩段隔 4（CSS 像素）。
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 4 * _px(context),
      children: [
        if (path != null)
          Text(
            path!,
            style: TapText.mono(11.6071, height: 11.6071 * _line, color: c.fg),
          ),
        if (text.isNotEmpty)
          Text(
            text,
            style: TapText.sans(_text, height: _text * _line, color: c.fg2),
          ),
      ],
    );
  }
}

/// 提問前的說明（AskLead）：CLI 提問前寫的那段話，左邊一條品牌色細線，預設展開、可以收起，太長的在框裡捲。CLI 交來的
/// 原文照回覆的樣子畫（`markdown`），從終端讀到的是純文字（跟卡片同一個字級）。讀不到時（`.approval-lead.is-missing`）
/// 說一句、給「到终端查看」；少了交出說明的 hook 時寫出原因，多一顆「重新连接」（排定了寫「已排定重新连接」，按不下）。
class _AskLead extends StatefulWidget {
  const _AskLead({super.key, required this.lead, this.questionCount = 1, this.markdown, required this.onTerminal});

  final AskLeadCard lead;
  final int questionCount;
  final Widget Function(String text)? markdown;
  final VoidCallback onTerminal;

  @override
  State<_AskLead> createState() => _AskLeadState();
}

class _AskLeadState extends State<_AskLead> {
  // 說明超過約 200 字或題目數大於 1 時預設收起，減少手機雙層捲動負擔。
  bool? _open;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final text = widget.lead.text;
    // 左邊的細線 2、內距 10、標題列的間距 8、箭頭 14、內文上面 4 是 CSS 像素；標題列至少高 28（觸控 36）。
    final px = _px(context);
    final line = Border(
      left: BorderSide(color: mix(c.brand, 0.45, c.border), width: 2 * px),
    );
    if (text == null) return _missing(context, c, line);
    final open = _open ?? (text.length <= 200 && widget.questionCount <= 1);
    final markdown = widget.lead.markdown;
    return Container(
      padding: EdgeInsets.only(left: 10 * px),
      decoration: BoxDecoration(border: line),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 鍵盤（`button.approval-lead-head`）：Tab 移得到、Enter／空白鍵收起或展開，外框是方角；切換時鎖定倒排捲動防跳屏。
          FocusTap(
            onTap: () => _holdCardGrowth(context, () => setState(() => _open = !open)),
            unit: px,
            child: Semantics(
              button: true,
              expanded: open,
              child: NoSelectTap(
                behavior: HitTestBehavior.opaque,
                onTap: () => _holdCardGrowth(context, () => setState(() => _open = !open)),
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: UiScale.touchOf(context) ? 36 : 28 * px),
                  child: Row(
                    children: [
                      Text(
                        '提问前的说明',
                        style: TapText.sans(_text, weight: FontWeight.w600, color: c.fg2),
                      ),
                      SizedBox(width: 8 * px),
                      Expanded(
                        child: Text(
                          markdown ? '回答后会出现在对话里' : '读自终端，回答后会出现在对话里',
                          style: TapText.sans(10.6786, color: c.mutedFg),
                        ),
                      ),
                      AnimatedRotation(
                        turns: open ? 0 : 0.5,
                        duration: TapMotion.fast,
                        curve: tapEase,
                        child: TapIconView(TapIcon.chevronUp, size: 14 * px, color: c.mutedFg),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (open)
            // `.approval-lead-text`：上外距 4 在捲動框外面（不跟著捲），框最高 40vh；補越界捲動接力。
            Padding(
              padding: EdgeInsets.only(top: 4 * px),
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.4),
                child: _RelayScrollView(
                  child: markdown
                      ? widget.markdown?.call(text) ?? Text(text, style: TapText.sans(14, height: 22.4, color: c.fg))
                      // 從終端讀的：卡片的字級與行高，照原樣換行。
                      : Text(
                          text,
                          style: TapText.sans(_text, height: _text * _line, color: c.fg),
                        ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 讀不到（`.approval-lead.is-missing`：一排可以換行，上下隔 4、左右隔 8，置中；字是 12.5×縮放的淡字）。觸控時按鈕高 36。
  Widget _missing(BuildContext context, TapColors c, Border line) {
    final hook = widget.lead.hook;
    // 按鈕至少 --hit 高（滑鼠 32 的 CSS 像素；以前電腦上給 31.6，放大後 34）；內距 10、間距 4 8 是 CSS 像素。
    final px = _px(context);
    final height = UiScale.touchOf(context) ? 36.0 : 32 * px;
    return Container(
      padding: EdgeInsets.only(left: 10 * px),
      decoration: BoxDecoration(border: line),
      child: Wrap(
        spacing: 8 * px,
        runSpacing: 4 * px,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(
            hook != null ? '此会话启动时尚未加上提供「提问前的说明」的 hook，说明在回答后才会出现在对话里；重新连接后，之后的提问会显示说明。' : '提问前的说明在回答后才会出现在对话里。',
            style: TapText.sans(11.6071, height: 11.6071 * _line, color: c.mutedFg),
          ),
          if (hook != null)
            // 網頁端的 title 只放在無障礙說明裡（App 沒有滑鼠停著浮出的說明）。
            Semantics(
              container: true,
              hint: '这一轮做完后用当前的设置重新连接，对话接着进行',
              child: TapTextButton(
                label: hook.scheduled ? '已排定重新连接' : '重新连接',
                lineHeight: _line,
                height: height,
                color: c.link,
                downFill: c.link.withValues(alpha: 0.10),
                onPressed: hook.scheduled ? null : hook.onReconnect,
              ),
            ),
          Semantics(
            container: true,
            child: TapTextButton(
              label: '到终端查看',
              lineHeight: _line,
              height: height,
              color: c.link,
              downFill: c.link.withValues(alpha: 0.10),
              onPressed: widget.onTerminal,
            ),
          ),
        ],
      ),
    );
  }
}

/// 拒絕並說明（DenyNote）：寫該怎麼做，CLI 不停下、照著接著做。團隊頁的審批卡也用它（文字與行為跟這裡一致）。
class DenyNote extends StatefulWidget {
  const DenyNote({
    super.key,
    required this.agent,
    required this.busy,
    required this.sending,
    required this.onSend,
    required this.onClose,
    this.addons,
    this.placeholder,
    this.sendLabel,
  });

  final FieldAddons? addons;
  final String agent;
  final bool busy;
  final bool sending;
  final ValueChanged<String> onSend;
  final VoidCallback onClose;
  final String? placeholder;
  final String? sendLabel;

  @override
  State<DenyNote> createState() => DenyNoteState();
}

class DenyNoteState extends State<DenyNote> {
  final _text = TextEditingController();
  final _field = GlobalKey<AddonFieldState>();

  /// 插件正在處理要送的字（轉換器還在載入）：先按不下。
  var _preparing = false;

  /// 剛展開：說明欄一拿到焦點時不捲到看得見（網頁端展開時畫面不動，說明欄可能有一半在下面）。螢幕鍵盤升起（下面讓出的高
  /// 變大）或過了 0.3 秒就放開，之後鍵盤讓開、打字時照常捲到看得見。
  var _hold = true;
  double? _insets;
  Timer? _release;

  @override
  void initState() {
    super.initState();
    _release = Timer(const Duration(milliseconds: 300), () {
      if (mounted) setState(() => _hold = false);
    });
  }

  @override
  void dispose() {
    _release?.cancel();
    _text.dispose();
    super.dispose();
  }

  /// 送出前交給插件（語言轉換在送出前轉換）；不讓送（轉換器載入失敗）時說明留著。
  Future<void> _send() async {
    final text = _text.text.trim();
    if (text.isEmpty || widget.busy || _preparing) return;
    final field = _field.currentState;
    // 沒有插件：直接送。
    if (field == null || !field.hasAddons) {
      widget.onSend(text);
      return;
    }
    setState(() => _preparing = true);
    String? prepared;
    try {
      prepared = await field.prepare(text);
    } finally {
      if (mounted) setState(() => _preparing = false);
    }
    if (prepared != null && mounted) widget.onSend(prepared.trim());
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final ready = _text.text.trim().isNotEmpty && !widget.busy && !_preparing;
    final insets = MediaQuery.viewInsetsOf(context).bottom;
    final start = _insets ??= insets;
    // `.approval-note` 隔 6、`.approval-note-row` 隔 4 8、說明欄至少 60 高、按鈕的圖示 14 與間距 5（CSS 像素）。
    final px = _px(context);
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      includeSemantics: false,
      onKeyEvent: (node, event) {
        final composing = _text.value.composing;
        if (event is KeyDownEvent &&
            event.logicalKey == LogicalKeyboardKey.escape &&
            !(composing.isValid && !composing.isCollapsed)) {
          widget.onClose();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _HoldReveal(
            hold: _hold && insets <= start,
            child: AddonField(
              key: _field,
              controller: _text,
              addons: widget.addons,
              label: '拒绝并告诉 ${widget.agent} 该怎么做',
              placeholder: widget.placeholder ?? '该怎么做，例如：别删 node_modules，改用 npm ci',
              minHeight: 60 * px,
              autofocus: !UiScale.touchOf(context),
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) => unawaited(_send()),
            ),
          ),
          SizedBox(height: 6 * px),
          Wrap(
            alignment: WrapAlignment.end,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 8 * px,
            runSpacing: 4 * px,
            children: [
              Text('不停下，照你说的接着做', style: TapText.sans(11.1429, color: c.mutedFg)),
              TapButton(label: '取消', small: true, onPressed: widget.onClose),
              _QuietDangerTint(
                active: true,
                child: TapButton(
                  label: widget.sendLabel ?? '拒绝并发送',
                  small: true,
                  quietDanger: true,
                  busy: widget.sending || _preparing,
                  iconSize: 14 * px,
                  gap: 5 * px,
                  onPressed: ready ? _send : null,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 擋住裡面的輸入框把自己捲到看得見（EditableText 拿到焦點時的 showOnScreen）：[hold] 時不往外傳。
class _HoldReveal extends SingleChildRenderObjectWidget {
  const _HoldReveal({required this.hold, super.child});

  final bool hold;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderHoldReveal()..hold = hold;

  @override
  void updateRenderObject(BuildContext context, _RenderHoldReveal renderObject) => renderObject.hold = hold;
}

class _RenderHoldReveal extends RenderProxyBox {
  var hold = false;

  @override
  void showOnScreen({
    RenderObject? descendant,
    Rect? rect,
    Duration duration = Duration.zero,
    Curve curve = Curves.ease,
  }) {
    if (hold) return;
    super.showOnScreen(descendant: descendant, rect: rect, duration: duration, curve: curve);
  }
}

/// 卡片裡寫幾句話的框（`.note-field`；拒绝并说明、提問的「其他」、改动的行內評論、PR 對話框共用）：聚焦時邊框變主色、
/// 外面一圈淡的光暈。內距 8 10、框 1、圓角 9、光暈 3、最高 160、最矮 60 都是固定的 CSS 像素，滑鼠操作時乘 desktopPx；
/// 字（`--field-font`，14×縮放）與行高 1.5 跟著介面大小（拒绝并说明、評論 60 高，PR 標題 37.5／電腦 39、說明 76.5／電腦 81）。
class NoteField extends StatefulWidget {
  const NoteField({
    super.key,
    required this.controller,
    required this.label,
    required this.placeholder,
    this.focusNode,
    this.minHeight,
    this.rows = 1,
    this.autofocus = false,
    this.maxLength = 2000,
    this.onChanged,
    this.onSubmitted,
  });

  final TextEditingController controller;
  final String label;
  final String placeholder;

  /// 外面給的焦點（插件跟著它決定要不要載入轉換）；沒給時自己建一個。
  final FocusNode? focusNode;

  /// 最矮多高（這裡的數，呼叫的地方已經照縮放換算；PR 標題的 `.pull-input` 是 0、提問的「其他」是 38）。沒給時照
  /// `.note-field` 的 60 CSS 像素。
  final double? minHeight;

  /// 至少畫幾行高（textarea 的 rows：PR 說明 3）：幾行的行高加上下內距與框。
  final int rows;

  /// 最多幾個字（`maxlength`；diff 的評論是 4000）。
  final int maxLength;
  final bool autofocus;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;

  @override
  State<NoteField> createState() => _NoteFieldState();
}

class _NoteFieldState extends State<NoteField> {
  FocusNode? _own;
  FocusNode get _focus => widget.focusNode ?? (_own ??= FocusNode());

  @override
  void initState() {
    super.initState();
    _focus.addListener(_focused);
  }

  void _focused() {
    if (mounted) setState(() {});
  }

  @override
  void didUpdateWidget(NoteField old) {
    super.didUpdateWidget(old);
    if (old.focusNode != widget.focusNode) {
      (old.focusNode ?? _own)?.removeListener(_focused);
      _focus.addListener(_focused);
    }
  }

  @override
  void dispose() {
    _focus.removeListener(_focused);
    _own?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    // 網頁端固定的 CSS 像素（滑鼠操作時整個畫面放大過 14/13，乘 desktopPx 才剛好）。
    final k = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final focused = _focus.hasFocus;
    // textarea：不繼承主題的字距。
    final style = TapText.sans(13, height: 19.5, color: c.fg, letterSpacing: noSpacing);
    // 最矮：`.note-field` 的 min-height 與 textarea 照 rows 撐出的高（幾行的行高加上下內距 16、框 2），取大的。
    final rowsHeight = widget.rows * 19.5 + 18 * k;
    final minHeight = math.max(widget.minHeight ?? 60 * k, rowsHeight);
    return Semantics(
      label: widget.label,
      textField: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _focus.requestFocus,
        child: AnimatedContainer(
          duration: TapMotion.fast,
          constraints: BoxConstraints(minHeight: minHeight, maxHeight: math.max(minHeight, 160 * k)),
          decoration: BoxDecoration(
            color: c.bg,
            borderRadius: BorderRadius.circular(TapSizes.radiusSm * 9 / 8 * k),
            border: Border.all(color: focused ? c.brand.withValues(alpha: 0.55) : c.border, width: k),
            boxShadow: [if (focused) BoxShadow(color: c.brand.withValues(alpha: 0.12), spreadRadius: 3 * k)],
          ),
          child: Focus(
            canRequestFocus: false,
            skipTraversal: true,
            onKeyEvent: (node, event) {
              if (widget.onSubmitted == null || event is! KeyDownEvent) return KeyEventResult.ignored;
              final composing = widget.controller.value.composing;
              if (composing.isValid && !composing.isCollapsed) return KeyEventResult.ignored;
              final enter =
                  event.logicalKey == LogicalKeyboardKey.enter || event.logicalKey == LogicalKeyboardKey.numpadEnter;
              if (!enter) return KeyEventResult.ignored;
              final kb = HardwareKeyboard.instance;
              if (kb.isMetaPressed || kb.isControlPressed) {
                widget.onSubmitted!(widget.controller.text);
                return KeyEventResult.handled;
              }
              return KeyEventResult.ignored;
            },
            child: CupertinoTextField(
              cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
              controller: widget.controller,
              focusNode: _focus,
              autofocus: widget.autofocus,
              decoration: null,
              padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
              // 框比一行字高時（說明欄至少 60 高）：字從上面排起（textarea 的樣子），不上下置中。
              textAlignVertical: TextAlignVertical.top,
              style: style,
              placeholder: widget.placeholder,
              placeholderStyle: style.copyWith(color: c.mutedFg),
              cursorColor: c.brand,
              minLines: 1,
              maxLines: null,
              keyboardType: TextInputType.multiline,
              inputFormatters: [LengthLimitingTextInputFormatter(widget.maxLength)],
              onChanged: widget.onChanged,
              onSubmitted: widget.onSubmitted,
            ),
          ),
        ),
      ),
    );
  }
}

/// CLI 的提問（QuestionForm）：每一題列出選項，單選點一個、多選點好幾個，也可以選「其他」自己寫；都答了才能提交。
/// 手機端多題（`questions.length >= 2`）採單題分步向導卡（頂部膠囊進度條、單選自動輕滑下一題、終頁匯總提交），根治倒排首屏掉題；
/// 桌面端空輸入框放行 1–9 選選項（左側低調控號）與 ⌘/Ctrl+Enter 提交。切換選項保留「其他」草稿，「不回答」加 600ms 防誤觸。
class QuestionForm extends StatefulWidget {
  const QuestionForm({
    super.key,
    required this.questions,
    required this.busy,
    required this.sending,
    required this.onAnswer,
    required this.onSkip,
    required this.onTerminal,
    this.terminal = '在终端里答',
    this.addons,
    this.skippable = true,
    this.exclusiveOther = false,
    this.inputBlocked = false,
    this.onTakeInput,
  });

  /// 最後那個文字按鈕的字：「在终端里答」。
  final String terminal;

  /// 有「不回答」（終端畫面的提問照畫面能不能跳過）。
  final bool skippable;

  /// 多選時「其他」不能跟勾選的選項一起送（終端畫面的提問）：選了「其他」就清掉勾選，勾了選項就收起「其他」。
  final bool exclusiveOther;

  /// 非控制端終端提問時停用並提示「切换到这台」。
  final bool inputBlocked;
  final VoidCallback? onTakeInput;

  /// 「其他」欄位上的插件。
  final FieldAddons? addons;
  final List<ApprovalQuestion> questions;
  final bool busy;
  final bool sending;
  final ValueChanged<Map<String, Object>> onAnswer;
  final VoidCallback onSkip;
  final VoidCallback onTerminal;

  @override
  State<QuestionForm> createState() => QuestionFormState();
}

class QuestionFormState extends State<QuestionForm> {
  /// 每一題選了哪些選項；「其他」的輸入控制器長期保留至 dispose，切換選項不遺失草稿。
  final _picked = <String, List<String>>{};
  final _others = <String, TextEditingController>{};

  /// 哪些題目目前處於選中「其他」的狀態。
  final _otherActive = <String>{};

  /// 每一題「其他」的欄位：送出前交給插件處理（例如語言轉換）。
  final _fields = <String, GlobalKey<AddonFieldState>>{};

  /// 每一題的定位鍵與首選項焦點，供未答完點擊「提交回答」時自動捲動聚焦。
  final _questionKeys = <String, GlobalKey>{};
  final _questionFocuses = <String, TapFocusNode>{};

  /// 手機多題分步向導目前步驟（0..N-1 為題目，N 為匯總提交頁）。
  var _step = 0;
  var _stepDirection = 1;
  Timer? _advanceTimer;

  /// 剛提示需要作答的第一道未答題。
  String? _unansweredHint;
  Timer? _hintTimer;
  Offset? _unansweredDown;
  var _active = true;

  /// 插件正在處理「其他」寫的字（轉換器還在載入）：先按不下，提交鍵轉圈。
  var _preparing = false;

  @override
  void initState() {
    super.initState();
    // 沒有選項的題目只能自己寫：一開始就是輸入框。
    for (final question in widget.questions) {
      if (question.options.isEmpty) {
        _others[question.question] = TextEditingController();
        _otherActive.add(question.question);
      }
    }
    FocusManager.instance.addEarlyKeyEventHandler(_onKey);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _active = TickerMode.valuesOf(context).enabled;
  }

  @override
  void dispose() {
    FocusManager.instance.removeEarlyKeyEventHandler(_onKey);
    _hintTimer?.cancel();
    _advanceTimer?.cancel();
    for (final controller in _others.values) {
      controller.dispose();
    }
    for (final node in _questionFocuses.values) {
      node.dispose();
    }
    super.dispose();
  }

  static int? _digitOf(LogicalKeyboardKey key) {
    const keys = [
      LogicalKeyboardKey.digit1,
      LogicalKeyboardKey.digit2,
      LogicalKeyboardKey.digit3,
      LogicalKeyboardKey.digit4,
      LogicalKeyboardKey.digit5,
      LogicalKeyboardKey.digit6,
      LogicalKeyboardKey.digit7,
      LogicalKeyboardKey.digit8,
      LogicalKeyboardKey.digit9,
    ];
    final digit = keys.indexOf(key);
    if (digit >= 0) return digit + 1;
    const numpads = [
      LogicalKeyboardKey.numpad1,
      LogicalKeyboardKey.numpad2,
      LogicalKeyboardKey.numpad3,
      LogicalKeyboardKey.numpad4,
      LogicalKeyboardKey.numpad5,
      LogicalKeyboardKey.numpad6,
      LogicalKeyboardKey.numpad7,
      LogicalKeyboardKey.numpad8,
      LogicalKeyboardKey.numpad9,
    ];
    final numpad = numpads.indexOf(key);
    return numpad >= 0 ? numpad + 1 : null;
  }

  bool _isContextInsideForm(BuildContext? nodeCtx) {
    if (nodeCtx == null || !nodeCtx.mounted) return false;
    var inside = identical(nodeCtx, context);
    if (inside) return true;
    nodeCtx.visitAncestorElements((ancestor) {
      if (identical(ancestor, context)) {
        inside = true;
        return false;
      }
      return true;
    });
    return inside;
  }

  /// 判斷目前聚焦的輸入元件是否應攔截 1–9：表單內輸入框、非空輸入框或組字中輸入框攔截；
  /// 桌面端空輸入卡（未打字）放行 1–9 快捷選取與 ⌘/Ctrl+Enter 提交。
  bool _inputBlocksShortcut({required bool allowEmptyExternal}) {
    if (!appInputFocused) return false;
    final primaryCtx = FocusManager.instance.primaryFocus?.context;
    if (primaryCtx == null || !primaryCtx.mounted) return true;
    if (!allowEmptyExternal || UiScale.touchOf(context)) return true;
    if (_isContextInsideForm(primaryCtx)) return true;
    final editable = primaryCtx.findAncestorStateOfType<EditableTextState>();
    if (editable == null || !editable.mounted) return true;
    final val = editable.widget.controller.value;
    if (val.text.isNotEmpty) return true;
    if (val.composing.isValid && !val.composing.isCollapsed) return true;
    return false;
  }

  /// 數字鍵 1–9 快捷選取（桌面端空輸入框放行）與 ⌘/Ctrl+Enter 提交。
  KeyEventResult _onKey(KeyEvent event) {
    if (!mounted || !_active || widget.busy || _preparing || event is! KeyDownEvent) return KeyEventResult.ignored;
    if (MenuFocus.holds(FocusManager.instance.primaryFocus?.context) || contextMenuOpen) {
      return KeyEventResult.ignored;
    }
    final render = context.findRenderObject();
    if (render is! RenderBox || !render.attached || !render.hasSize) return KeyEventResult.ignored;
    final kb = HardwareKeyboard.instance;
    final key = event.logicalKey;
    // ⌘/Ctrl+Enter 提交已答完的提問表單。
    if ((key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) &&
        (kb.isMetaPressed || kb.isControlPressed) &&
        !kb.isShiftPressed &&
        !kb.isAltPressed) {
      if (!_inputBlocksShortcut(allowEmptyExternal: true) && widget.questions.every(_answered)) {
        unawaited(_submit());
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (_inputBlocksShortcut(allowEmptyExternal: true)) return KeyEventResult.ignored;
    if (kb.isControlPressed || kb.isMetaPressed || kb.isAltPressed) return KeyEventResult.ignored;
    final number = _digitOf(key);
    if (number == null) return KeyEventResult.ignored;
    final withOptions = widget.questions.where((q) => q.options.isNotEmpty).toList();
    if (withOptions.isEmpty) return KeyEventResult.ignored;
    // 優先套用在目前焦點所在的題目，其次為第一道未答題，若皆已作答則為第一題。
    ApprovalQuestion? target;
    final primary = FocusManager.instance.primaryFocus;
    final primaryCtx = primary?.context;
    if (primaryCtx != null) {
      for (final question in withOptions) {
        final ctx = _questionKeys[question.question]?.currentContext;
        if (ctx != null) {
          var inside = identical(primaryCtx, ctx);
          if (!inside) {
            primaryCtx.visitAncestorElements((ancestor) {
              if (identical(ancestor, ctx)) {
                inside = true;
                return false;
              }
              return true;
            });
          }
          if (inside) {
            target = question;
            break;
          }
        }
      }
    }
    target ??= withOptions.where((q) => !_answered(q)).firstOrNull ?? withOptions.first;
    if (number <= target.options.length) {
      _choose(target, target.options[number - 1].label);
      return KeyEventResult.handled;
    }
    if (number == target.options.length + 1) {
      _toggleOther(target);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _goToStep(int next) {
    _advanceTimer?.cancel();
    final clamped = next.clamp(0, widget.questions.length);
    if (clamped == _step) return;
    _holdCardGrowth(
      context,
      () => setState(() {
        _stepDirection = clamped >= _step ? 1 : -1;
        _step = clamped;
      }),
    );
  }

  bool _isWizard(BuildContext context) =>
      UiScale.touchOf(context) && UiScale.mobileOf(context) && widget.questions.length >= 2;

  void _focusFirstUnanswered() {
    final firstIndex = widget.questions.indexWhere((q) => !_answered(q));
    if (firstIndex < 0) return;
    final first = widget.questions[firstIndex];
    final wizard = _isWizard(context);
    setState(() {
      _unansweredHint = first.question;
      if (wizard) {
        _stepDirection = firstIndex >= _step ? 1 : -1;
        _step = firstIndex;
      }
    });
    _hintTimer?.cancel();
    _hintTimer = Timer(const Duration(milliseconds: 2500), () {
      if (mounted) setState(() => _unansweredHint = null);
    });
    final ctx = _questionKeys[first.question]?.currentContext;
    if (ctx != null) {
      final reverse = Scrollable.maybeOf(ctx)?.axisDirection == AxisDirection.up;
      unawaited(
        Scrollable.ensureVisible(
          ctx,
          duration: const Duration(milliseconds: 220),
          curve: tapEase,
          alignment: reverse ? 0.8 : 0.2,
        ),
      );
    }
    _questionFocuses[first.question]?.requestFocus();
  }

  Object _answer(ApprovalQuestion question, [Map<String, String>? written]) {
    final chosen = _picked[question.question] ?? const [];
    final otherOn = question.options.isEmpty || _otherActive.contains(question.question);
    final other = !otherOn
        ? ''
        : written != null
        ? (written[question.question] ?? '')
        : (_others[question.question]?.text.trim() ?? '');
    if (question.multiSelect) return other.isNotEmpty ? [...chosen, other] : chosen;
    return otherOn ? other : (chosen.firstOrNull ?? '');
  }

  bool _answered(ApprovalQuestion question) {
    final answer = _answer(question);
    return answer is String ? answer.isNotEmpty : (answer as List).isNotEmpty;
  }

  String _answerPreview(ApprovalQuestion question) {
    final ans = _answer(question);
    if (ans is List) return ans.isEmpty ? '未作答' : ans.join('、');
    final s = ans.toString().trim();
    return s.isEmpty ? '未作答' : s;
  }

  void _choose(ApprovalQuestion question, String label) {
    final wizard = _isWizard(context);
    setState(() {
      final list = _picked[question.question] ?? const [];
      _picked[question.question] = question.multiSelect
          ? (list.contains(label) ? [...list.where((item) => item != label)] : [...list, label])
          : [label];
      // 單選：切換選項只取消「其他」選中態，保留使用者在「其他」輸入的草稿避免誤點遺失。
      if (!question.multiSelect || widget.exclusiveOther) _otherActive.remove(question.question);
      if (_unansweredHint == question.question && _answered(question)) _unansweredHint = null;
    });
    // 手機多題單選：選完後輕滑切換至下一道未答題（或終頁匯總）。
    if (wizard && !question.multiSelect && _step < widget.questions.length) {
      final currentStep = _step;
      _advanceTimer?.cancel();
      _advanceTimer = Timer(const Duration(milliseconds: 220), () {
        if (!mounted || _step != currentStep) return;
        final nextUnanswered = widget.questions.indexWhere((q) => !_answered(q));
        final target = nextUnanswered >= 0
            ? (currentStep + 1 < widget.questions.length ? currentStep + 1 : nextUnanswered)
            : widget.questions.length;
        _goToStep(target);
      });
    }
  }

  void _toggleOther(ApprovalQuestion question) {
    _advanceTimer?.cancel();
    _holdCardGrowth(
      context,
      () => setState(() {
        if (_otherActive.remove(question.question)) return;
        _others.putIfAbsent(question.question, TextEditingController.new);
        _otherActive.add(question.question);
        if (!question.multiSelect || widget.exclusiveOther) _picked[question.question] = const [];
      }),
    );
  }

  /// 分步精靈切走前幾題後該題的 AddonField 已卸載，送出時仍暫時套用插件轉換（例如語言轉換）。
  Future<String?> _prepareUnmounted(TextEditingController controller, String text) async {
    final factory = widget.addons;
    if (factory == null) return text;
    final focus = FocusNode();
    final addons = factory(controller, focus);
    try {
      return await prepareSendWith(addons, text);
    } finally {
      for (final addon in addons) {
        addon.dispose();
      }
      focus.dispose();
    }
  }

  /// 「其他」寫的字先交給插件（語言轉換在送出前轉換）；有一個不讓送（轉換器載入失敗）就不交回。
  Future<void> _submit() async {
    if (widget.busy || _preparing || !widget.questions.every(_answered)) return;
    // 沒有插件：直接交回。
    final activeOtherKeys = [
      for (final q in widget.questions)
        if (q.options.isEmpty || _otherActive.contains(q.question)) q.question,
    ];
    final hasAnyAddon = activeOtherKeys.any((question) {
      final state = _fields[question]?.currentState;
      if (state != null) return state.hasAddons;
      return widget.addons != null && (_others[question]?.text.trim().isNotEmpty ?? false);
    });
    if (!hasAnyAddon) {
      widget.onAnswer({for (final question in widget.questions) question.question: _answer(question)});
      return;
    }
    final written = <String, String>{};
    setState(() => _preparing = true);
    try {
      for (final question in activeOtherKeys) {
        final controller = _others[question];
        if (controller == null) continue;
        final text = controller.text.trim();
        if (text.isEmpty) continue;
        final state = _fields[question]?.currentState;
        final prepared = state != null ? await state.prepare(text) : await _prepareUnmounted(controller, text);
        if (prepared == null) return;
        written[question] = prepared;
      }
    } finally {
      if (mounted) setState(() => _preparing = false);
    }
    if (!mounted) return;
    widget.onAnswer({for (final question in widget.questions) question.question: _answer(question, written)});
  }

  Widget _buildStepPills(BuildContext context, double px) {
    final c = TapTheme.colorsOf(context);
    final total = widget.questions.length;
    final answeredCount = widget.questions.where(_answered).length;
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        spacing: 6 * px,
        children: [
          for (var i = 0; i < total; i++) ...[
            () {
              final q = widget.questions[i];
              final done = _answered(q);
              final active = _step == i;
              final pillLabel = q.header != null && q.header!.isNotEmpty ? '${i + 1} ${q.header}' : '第 ${i + 1} 题';
              return TouchHitPad(
                minWidth: 36,
                minHeight: 36,
                child: FocusTap(
                  onTap: () => _goToStep(i),
                  radius: TapSizes.radiusPill,
                  unit: px,
                  child: Semantics(
                    container: true,
                    button: true,
                    selected: active,
                    label: '$pillLabel${done ? '，已作答' : '，未作答'}',
                    excludeSemantics: true,
                    child: NoSelectTap(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => _goToStep(i),
                      child: AnimatedContainer(
                        duration: TapMotion.fast,
                        height: 28 * px,
                        padding: EdgeInsets.symmetric(horizontal: 10 * px),
                        decoration: BoxDecoration(
                          color: active
                              ? c.brandSoft
                              : done
                              ? mix(c.success, 0.12, c.surface, space: MixSpace.oklab)
                              : c.muted,
                          border: Border.all(
                            color: active
                                ? c.brand.withValues(alpha: 0.65)
                                : done
                                ? mix(c.success, 0.35, c.border, space: MixSpace.oklab)
                                : c.border,
                            width: px,
                          ),
                          borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          spacing: 4 * px,
                          children: [
                            Text(
                              '${i + 1}',
                              style: TapText.sans(
                                11.1429,
                                height: 15,
                                weight: FontWeight.w600,
                                color: active
                                    ? c.brand
                                    : done
                                    ? c.success
                                    : c.mutedFg,
                              ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                            ),
                            if (done)
                              TapIconView(
                                TapIcon.check,
                                size: 11 * px,
                                stroke: 2.5,
                                color: active ? c.brand : c.success,
                              )
                            else if (active)
                              Text('…', style: TapText.sans(11, height: 14, color: c.brand)),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              );
            }(),
          ],
          TouchHitPad(
            minWidth: 40,
            minHeight: 36,
            child: FocusTap(
              onTap: () => _goToStep(total),
              radius: TapSizes.radiusPill,
              unit: px,
              child: Semantics(
                container: true,
                button: true,
                selected: _step == total,
                label: '汇总提交，已答 $answeredCount/$total',
                excludeSemantics: true,
                child: NoSelectTap(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => _goToStep(total),
                  child: AnimatedContainer(
                    duration: TapMotion.fast,
                    height: 28 * px,
                    padding: EdgeInsets.symmetric(horizontal: 10 * px),
                    decoration: BoxDecoration(
                      color: _step == total ? c.brandSoft : c.muted,
                      border: Border.all(color: _step == total ? c.brand.withValues(alpha: 0.65) : c.border, width: px),
                      borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                    ),
                    child: Center(
                      child: Text(
                        '汇总 $answeredCount/$total',
                        style: TapText.sans(
                          11.1429,
                          height: 15,
                          weight: FontWeight.w600,
                          color: _step == total ? c.brand : (answeredCount == total ? c.fg : c.mutedFg),
                        ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSummaryStep(BuildContext context, double px) {
    final c = TapTheme.colorsOf(context);
    return Column(
      key: const ValueKey('wizard-summary'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8 * px,
      children: [
        Text(
          '确认回答（点击任意一题可修改）',
          style: TapText.sans(11.6071, height: 17, weight: FontWeight.w600, color: c.fg2),
        ),
        for (final (index, question) in widget.questions.indexed)
          FocusTap(
            onTap: () => _goToStep(index),
            radius: TapSizes.radiusMd * px,
            unit: px,
            child: Semantics(
              container: true,
              button: true,
              label: '第 ${index + 1} 题：${question.question}，回答：${_answerPreview(question)}',
              excludeSemantics: true,
              child: NoSelectTap(
                behavior: HitTestBehavior.opaque,
                onTap: () => _goToStep(index),
                child: Container(
                  padding: EdgeInsets.symmetric(horizontal: 11 * px, vertical: 9 * px),
                  decoration: BoxDecoration(
                    color: _answered(question) ? c.bg : mix(c.warning, 0.08, c.surface, space: MixSpace.oklab),
                    border: Border.all(
                      color: _answered(question) ? c.border : mix(c.warning, 0.4, c.border, space: MixSpace.oklab),
                      width: px,
                    ),
                    borderRadius: BorderRadius.circular(TapSizes.radiusMd * px),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 8 * px,
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          spacing: 2 * px,
                          children: [
                            Text(
                              '${index + 1}. ${question.question}',
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TapText.sans(11.6071, height: 17, weight: FontWeight.w500, color: c.fg2),
                            ),
                            Text(
                              _answerPreview(question),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TapText.sans(
                                12.0714,
                                height: 18,
                                weight: FontWeight.w600,
                                color: _answered(question) ? c.fg : c.warning,
                              ),
                            ),
                          ],
                        ),
                      ),
                      TapIconView(TapIcon.pencil, size: 13 * px, color: c.mutedFg),
                    ],
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final ready = !widget.busy && !_preparing && widget.questions.every(_answered);
    final touch = UiScale.touchOf(context);
    final wizard = _isWizard(context);
    final px = _px(context);
    final btnHeight = touch ? 42.0 : null;
    final submitButton = Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: !ready && !widget.busy && !_preparing ? (event) => _unansweredDown = event.position : null,
      onPointerUp: !ready && !widget.busy && !_preparing
          ? (event) {
              final start = _unansweredDown;
              _unansweredDown = null;
              if (start != null && (event.position - start).distance < 18) _focusFirstUnanswered();
            }
          : null,
      onPointerCancel: (_) => _unansweredDown = null,
      child: TapButton(
        label: '提交回答',
        small: true,
        primary: true,
        block: true,
        height: btnHeight,
        leading: _line,
        busy: widget.sending || _preparing,
        icon: TapIcon.check,
        iconSize: 14 * px,
        iconStroke: 2,
        gap: 5 * px,
        onPressed: ready ? _submit : null,
      ),
    );

    if (wizard) {
      final total = widget.questions.length;
      final step = _step.clamp(0, total);
      final onSummary = step == total;
      final currentQuestion = onSummary ? null : widget.questions[step];
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.inputBlocked) ...[_TakeInputNotice(onTakeInput: widget.onTakeInput), SizedBox(height: 10 * px)],
          _buildStepPills(context, px),
          SizedBox(height: 12 * px),
          AnimatedSwitcher(
            duration: TapMotion.normal,
            switchInCurve: tapEase,
            switchOutCurve: Curves.easeIn,
            transitionBuilder: (child, anim) {
              final slide = Tween<Offset>(begin: Offset(0.06 * _stepDirection, 0), end: Offset.zero).animate(anim);
              return FadeTransition(
                opacity: anim,
                child: SlideTransition(position: slide, child: child),
              );
            },
            child: onSummary
                ? _buildSummaryStep(context, px)
                : _Question(
                    key: _questionKeys.putIfAbsent(currentQuestion!.question, GlobalKey.new),
                    question: currentQuestion,
                    chosen: _picked[currentQuestion.question] ?? const [],
                    other: _otherActive.contains(currentQuestion.question) || currentQuestion.options.isEmpty
                        ? _others[currentQuestion.question]
                        : null,
                    field: _fields.putIfAbsent(currentQuestion.question, GlobalKey<AddonFieldState>.new),
                    firstFocus: _questionFocuses.putIfAbsent(currentQuestion.question, TapFocusNode.new),
                    highlight: _unansweredHint == currentQuestion.question && !_answered(currentQuestion),
                    addons: widget.addons,
                    exclusiveOther: widget.exclusiveOther,
                    showShortcutDigits: false,
                    onChoose: (label) => _choose(currentQuestion, label),
                    onOther: () => _toggleOther(currentQuestion),
                    onChanged: () => setState(() {
                      if (_unansweredHint == currentQuestion.question && _answered(currentQuestion)) {
                        _unansweredHint = null;
                      }
                    }),
                    onSubmit: () {
                      if (ready) {
                        unawaited(_submit());
                      } else {
                        _goToStep(step + 1);
                      }
                    },
                  ),
          ),
          SizedBox(height: 12 * px),
          ApprovalActions(
            buttons: [
              if (step > 0)
                TapButton(
                  label: '上一题',
                  small: true,
                  block: true,
                  height: btnHeight,
                  leading: _line,
                  onPressed: widget.busy ? null : () => _goToStep(step - 1),
                ),
              if (onSummary || ready)
                submitButton
              else
                TapButton(
                  label: step + 1 < total ? '下一题' : '查看汇总',
                  small: true,
                  primary: currentQuestion != null && _answered(currentQuestion),
                  block: true,
                  height: btnHeight,
                  leading: _line,
                  trailingIcon: TapIcon.chevronRight,
                  iconSize: 14 * px,
                  gap: 4 * px,
                  onPressed: widget.busy ? null : () => _goToStep(step + 1),
                ),
              if (widget.skippable)
                _ArmedQuietDangerButton(
                  key: ValueKey('ask-skip:${widget.key}'),
                  label: '不回答',
                  height: btnHeight,
                  onPressed: widget.busy ? null : widget.onSkip,
                ),
            ],
            terminal: widget.terminal,
            onTerminal: widget.onTerminal,
          ),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.inputBlocked) ...[_TakeInputNotice(onTakeInput: widget.onTakeInput), SizedBox(height: 10 * px)],
        for (final question in widget.questions) ...[
          _Question(
            key: _questionKeys.putIfAbsent(question.question, GlobalKey.new),
            question: question,
            chosen: _picked[question.question] ?? const [],
            other: _otherActive.contains(question.question) || question.options.isEmpty
                ? _others[question.question]
                : null,
            field: _fields.putIfAbsent(question.question, GlobalKey<AddonFieldState>.new),
            firstFocus: _questionFocuses.putIfAbsent(question.question, TapFocusNode.new),
            highlight: _unansweredHint == question.question && !_answered(question),
            addons: widget.addons,
            exclusiveOther: widget.exclusiveOther,
            showShortcutDigits: !touch,
            onChoose: (label) => _choose(question, label),
            onOther: () => _toggleOther(question),
            onChanged: () => setState(() {
              if (_unansweredHint == question.question && _answered(question)) _unansweredHint = null;
            }),
            onSubmit: _submit,
          ),
          SizedBox(height: 14 * px),
        ],
        ApprovalActions(
          buttons: [
            submitButton,
            if (widget.skippable)
              _ArmedQuietDangerButton(
                key: ValueKey('ask-skip:${widget.key}'),
                label: '不回答',
                height: btnHeight,
                onPressed: widget.busy ? null : widget.onSkip,
              ),
          ],
          terminal: widget.terminal,
          onTerminal: widget.onTerminal,
        ),
      ],
    );
  }
}

/// 一題（`.ask-question`）：標題（小標籤、題目、可多选），下面每個選項一列，最後是「其他」。
class _Question extends StatelessWidget {
  const _Question({
    super.key,
    required this.question,
    required this.chosen,
    required this.other,
    required this.onChoose,
    required this.onOther,
    required this.onChanged,
    required this.onSubmit,
    required this.field,
    this.firstFocus,
    this.highlight = false,
    this.addons,
    this.exclusiveOther = false,
    this.showShortcutDigits = false,
  });

  final ApprovalQuestion question;

  /// 多選時「其他」不能跟勾選的選項一起送（見 [QuestionForm.exclusiveOther]）。
  final bool exclusiveOther;
  final bool showShortcutDigits;
  final List<String> chosen;
  final TextEditingController? other;

  /// 「其他」的欄位（送出前交給插件）與它上面的插件。
  final GlobalKey<AddonFieldState> field;
  final FocusNode? firstFocus;
  final bool highlight;
  final FieldAddons? addons;
  final ValueChanged<String> onChoose;
  final VoidCallback onOther;
  final VoidCallback onChanged;
  final VoidCallback onSubmit;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final header = question.header;
    // `legend` 隔 4 8、下面留 8，`.ask-header` 內距 1 8，`.ask-options` 一列一列隔 6，`.ask-other` 至少 38 高（CSS 像素）。
    final px = _px(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 8 * px,
          runSpacing: 4 * px,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (header != null && header.isNotEmpty)
              Container(
                padding: EdgeInsets.symmetric(horizontal: 8 * px, vertical: px),
                decoration: BoxDecoration(color: c.brandSoft, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
                child: Text(
                  header,
                  style: TapText.sans(10.6786, height: 16.5518, weight: FontWeight.w600, color: c.brand),
                ),
              ),
            Text(
              question.question,
              style: TapText.sans(_text, height: _text * _line, weight: FontWeight.w600, color: c.fg),
            ),
            if (question.multiSelect) Text('可多选', style: TapText.sans(11.1429, height: 17.2714, color: c.mutedFg)),
            if (highlight)
              Text(
                '请先回答此题',
                style: TapText.sans(11.1429, height: 17.2714, weight: FontWeight.w600, color: c.warning),
              ),
          ],
        ),
        SizedBox(height: 8 * px),
        Semantics(
          container: true,
          explicitChildNodes: true,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (index, option) in question.options.indexed) ...[
                _Option(
                  label: option.label,
                  description: option.description,
                  multi: question.multiSelect,
                  on: chosen.contains(option.label),
                  shortcutDigit: showShortcutDigits && index < 9 ? index + 1 : null,
                  focusNode: index == 0 ? firstFocus : null,
                  onTap: () => onChoose(option.label),
                ),
                SizedBox(height: 6 * px),
              ],
              // 沒有選項（Write-in）：只有下面的輸入框。
              if (question.options.isNotEmpty)
                _Option(
                  label: '其他',
                  description: exclusiveOther && question.multiSelect ? '自己写回答（不能与勾选的选项同时提交）' : '自己写回答',
                  multi: question.multiSelect,
                  on: other != null,
                  shortcutDigit: showShortcutDigits && question.options.length < 9 ? question.options.length + 1 : null,
                  onTap: onOther,
                ),
              if (other != null) ...[
                if (question.options.isNotEmpty) SizedBox(height: 6 * px),
                AddonField(
                  key: field,
                  controller: other!,
                  addons: addons,
                  label: question.options.isEmpty ? '「${question.question}」的回答' : '「${question.question}」的其他回答',
                  placeholder: '写下你的回答',
                  minHeight: 38 * px,
                  // 觸控裝置不強制自動聚焦，避免點開「其他」瞬間鍵盤彈起蓋住提交鈕。
                  autofocus: !UiScale.touchOf(context),
                  onChanged: (_) => onChanged(),
                  onSubmitted: (_) => onSubmit(),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

/// 一個選項（`.ask-option`）：單選是圓點、多選是方框，選中時填滿品牌色、整列淡品牌底；桌面端左側附低調快捷鍵數字。
class _Option extends StatelessWidget {
  const _Option({
    required this.label,
    this.description,
    required this.multi,
    required this.on,
    this.shortcutDigit,
    this.focusNode,
    required this.onTap,
  });

  final String label;
  final String? description;
  final bool multi;
  final bool on;
  final int? shortcutDigit;
  final FocusNode? focusNode;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = _px(context);
    return FocusTap(
      onTap: onTap,
      focusNode: focusNode,
      radius: TapSizes.radiusMd * px,
      unit: px,
      child: Semantics(
        button: true,
        checked: on,
        inMutuallyExclusiveGroup: !multi,
        label: [label, ?description].join('，'),
        excludeSemantics: true,
        child: NoSelectTap(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: AnimatedContainer(
            duration: TapMotion.fast,
            padding: EdgeInsets.symmetric(horizontal: 12 * px, vertical: 8 * px),
            decoration: BoxDecoration(
              color: on ? c.brandSoft : c.bg,
              borderRadius: BorderRadius.circular(TapSizes.radiusMd * px),
              border: Border.all(color: on ? c.brand.withValues(alpha: 0.7) : c.border, width: px),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: EdgeInsets.only(top: 2 * px),
                  child: _Mark(multi: multi, on: on, px: px),
                ),
                if (shortcutDigit != null) ...[
                  SizedBox(width: 7 * px),
                  Padding(
                    padding: EdgeInsets.only(top: 2 * px),
                    child: ExcludeSemantics(
                      child: Container(
                        width: 16 * px,
                        height: 16 * px,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: on ? c.brand.withValues(alpha: 0.14) : c.muted,
                          borderRadius: BorderRadius.circular(4 * px),
                        ),
                        child: Text(
                          '$shortcutDigit',
                          style: TapText.mono(
                            9.8,
                            height: 12,
                            weight: FontWeight.w500,
                            color: on ? c.brand : c.mutedFg.withValues(alpha: 0.8),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
                SizedBox(width: 9 * px),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        label,
                        style: TapText.sans(_text, height: _text * _line, weight: FontWeight.w500, color: c.fg),
                      ),
                      if (description != null && description!.isNotEmpty) ...[
                        SizedBox(height: px),
                        Text(description!, style: TapText.sans(11.1429, height: 16.1571, color: c.mutedFg)),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 非控制端終端審批提示列：說明目前由其他裝置持有輸入權，附「切换到这台」直接接管按鈕。
class _TakeInputNotice extends StatelessWidget {
  const _TakeInputNotice({this.onTakeInput});

  final VoidCallback? onTakeInput;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = _px(context);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 10 * px, vertical: 8 * px),
      decoration: BoxDecoration(
        color: mix(c.warning, 0.08, c.surface, space: MixSpace.oklab),
        border: Border.all(
          color: mix(c.warning, 0.3, c.border, space: MixSpace.oklab),
          width: px,
        ),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * px),
      ),
      child: Wrap(
        spacing: 8 * px,
        runSpacing: 6 * px,
        crossAxisAlignment: WrapCrossAlignment.center,
        alignment: WrapAlignment.spaceBetween,
        children: [
          Text('当前由其他设备控制，切换输入权后即可在此操作', style: TapText.sans(11.1429, height: 16.5, color: c.fg2)),
          if (onTakeInput != null)
            TapButton(label: '切换到这台', small: true, primary: true, pill: true, onPressed: onTakeInput),
        ],
      ),
    );
  }
}

/// 帶 600ms 防誤觸武裝的弱危險按鈕（用於長計畫裸「拒绝」與提問「不回答」）。
class _ArmedQuietDangerButton extends StatefulWidget {
  const _ArmedQuietDangerButton({
    super.key,
    required this.label,
    this.height,
    this.busy = false,
    required this.onPressed,
  });

  final String label;
  final double? height;
  final bool busy;
  final VoidCallback? onPressed;

  @override
  State<_ArmedQuietDangerButton> createState() => _ArmedQuietDangerButtonState();
}

class _ArmedQuietDangerButtonState extends State<_ArmedQuietDangerButton> {
  var _armed = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer(const Duration(milliseconds: 600), () {
      if (mounted) setState(() => _armed = true);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _QuietDangerTint(
    active: true,
    child: TapButton(
      label: widget.label,
      small: true,
      quietDanger: true,
      block: true,
      height: widget.height,
      leading: _line,
      busy: widget.busy,
      onPressed: _armed ? widget.onPressed : null,
    ),
  );
}

/// 長計畫（ExitPlanMode）全屏閱讀與段落引用批注面板：完整 Markdown + 點擊段落加入批注引用 + 吸底批准／修改意見欄。
class _PlanFullscreenBody extends StatefulWidget {
  const _PlanFullscreenBody({
    required this.text,
    required this.agent,
    required this.busy,
    this.addons,
    this.onApprove,
    this.onRevise,
  });

  final String text;
  final String agent;
  final bool busy;
  final FieldAddons? addons;
  final VoidCallback? onApprove;
  final ValueChanged<String>? onRevise;

  @override
  State<_PlanFullscreenBody> createState() => _PlanFullscreenBodyState();
}

class _PlanFullscreenBodyState extends State<_PlanFullscreenBody> {
  var _revising = false;
  final _feedback = TextEditingController();
  final _quotedSections = <int>{};
  late final List<String> _sections = _splitPlanSections(widget.text);

  static List<String> _splitPlanSections(String markdown) {
    final parts = <String>[];
    final buf = StringBuffer();
    var inFence = false;
    for (final line in markdown.split('\n')) {
      final trimmed = line.trimLeft();
      if (trimmed.startsWith('```') || trimmed.startsWith('~~~')) {
        inFence = !inFence;
      }
      if (!inFence && trimmed.isEmpty && buf.isNotEmpty) {
        parts.add(buf.toString().trimRight());
        buf.clear();
      } else {
        if (buf.isNotEmpty) buf.writeln();
        buf.write(line);
      }
    }
    if (buf.isNotEmpty) parts.add(buf.toString().trimRight());
    return parts.where((p) => p.trim().isNotEmpty).toList();
  }

  @override
  void dispose() {
    _feedback.dispose();
    super.dispose();
  }

  void _toggleQuote(int index) {
    final raw = _sections[index].trim();
    final firstLine = raw.split('\n').first.trim();
    final excerpt = firstLine.length > 80 ? '${firstLine.substring(0, 80)}…' : firstLine;
    setState(() {
      if (_quotedSections.remove(index)) return;
      _quotedSections.add(index);
      _revising = true;
      final quote = '> $excerpt\n';
      final cur = _feedback.text;
      final next = cur.isEmpty ? quote : (cur.endsWith('\n') ? '$cur\n$quote' : '$cur\n\n$quote');
      _feedback.value = TextEditingValue(
        text: next,
        selection: TextSelection.collapsed(offset: next.length),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = _px(context);
    final safeBottom = MediaQuery.paddingOf(context).bottom;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(16 * px, 8 * px, 16 * px, 4 * px),
          child: Text('点击任意段落可快速引用至修改意见', style: TapText.sans(11.1429, height: 16, color: c.mutedFg)),
        ),
        Expanded(
          child: SelectionArea(
            child: ListView.separated(
              padding: EdgeInsets.fromLTRB(16 * px, 6 * px, 16 * px, 16 * px),
              itemCount: _sections.length,
              separatorBuilder: (context, index) => SizedBox(height: 8 * px),
              itemBuilder: (context, index) {
                final quoted = _quotedSections.contains(index);
                return GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onTap: widget.onRevise == null ? null : () => _toggleQuote(index),
                  child: AnimatedContainer(
                    duration: TapMotion.fast,
                    padding: EdgeInsets.symmetric(horizontal: 10 * px, vertical: 6 * px),
                    decoration: BoxDecoration(
                      color: quoted ? c.brandSoft.withValues(alpha: 0.5) : null,
                      border: Border(
                        left: BorderSide(color: quoted ? c.brand : const Color(0x00000000), width: 2.5 * px),
                      ),
                      borderRadius: BorderRadius.circular(TapSizes.radiusSm * px),
                    ),
                    child: MarkdownView(_sections[index], fontSize: 13.5, lineHeight: 1.6, color: c.fg, live: true),
                  ),
                );
              },
            ),
          ),
        ),
        if (widget.onApprove != null || widget.onRevise != null)
          Container(
            padding: EdgeInsets.fromLTRB(16 * px, 10 * px, 16 * px, math.max(12 * px, safeBottom + 10)),
            decoration: BoxDecoration(
              color: c.bg,
              border: Border(
                top: BorderSide(color: c.border, width: px),
              ),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 8 * px,
              children: [
                if (_revising && widget.onRevise != null) ...[
                  NoteField(
                    controller: _feedback,
                    label: '计划修改意见',
                    placeholder: '写下修改意见，或点击上方段落引用批注…',
                    minHeight: 60 * px,
                    onChanged: (_) => setState(() {}),
                    onSubmitted: (_) {
                      final msg = _feedback.text.trim();
                      if (msg.isNotEmpty) widget.onRevise!(msg);
                    },
                  ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    spacing: 8 * px,
                    children: [
                      TapButton(label: '取消', small: true, onPressed: () => setState(() => _revising = false)),
                      TapButton(
                        label: '发送修改意见',
                        small: true,
                        primary: true,
                        onPressed: widget.busy || _feedback.text.trim().isEmpty
                            ? null
                            : () => widget.onRevise!(_feedback.text.trim()),
                      ),
                    ],
                  ),
                ] else
                  Row(
                    spacing: 8 * px,
                    children: [
                      if (widget.onRevise != null)
                        Expanded(
                          child: TapButton(
                            label: '提修改意见',
                            block: true,
                            onPressed: widget.busy ? null : () => setState(() => _revising = true),
                          ),
                        ),
                      if (widget.onApprove != null)
                        Expanded(
                          child: TapButton(
                            label: '批准并开始',
                            primary: true,
                            block: true,
                            icon: TapIcon.check,
                            onPressed: widget.busy ? null : widget.onApprove,
                          ),
                        ),
                    ],
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

/// 深色模式下提亮「拒绝」等弱危險按鈕文字與細框對比（微紅底配細紅框），淺色維持原語意色。
class _QuietDangerTint extends StatelessWidget {
  const _QuietDangerTint({required this.active, required this.child});

  final bool active;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!active) return child;
    final theme = TapTheme.of(context);
    if (!theme.dark) return child;
    final c = theme.colors;
    return theme.copyWith(
      colors: c.copyWith(destructive: mix(const Color(0xffffffff), 0.35, c.destructive)),
      child: child,
    );
  }
}

/// 選項前面的圓點或方框（`.ask-mark`）：16 見方、1.5 的框；選中時填滿品牌色，單選中間一個白點、多選一個白勾。
class _Mark extends StatelessWidget {
  const _Mark({required this.multi, required this.on, this.px = 1});

  final bool multi;
  final bool on;

  /// 固定的 CSS 像素乘多少（滑鼠操作時 desktopPx）。
  final double px;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return AnimatedContainer(
      duration: TapMotion.fast,
      width: 16 * px,
      height: 16 * px,
      decoration: BoxDecoration(
        color: on ? c.brand : null,
        shape: multi ? BoxShape.rectangle : BoxShape.circle,
        borderRadius: multi ? BorderRadius.circular(4 * px) : null,
        border: Border.all(color: on ? c.brand : c.mutedFg, width: 1.5 * px),
      ),
      child: !on
          ? null
          : multi
          ? CustomPaint(painter: _Tick(c.brandFg, px))
          : Center(
              child: Container(
                width: (16 - 3 - 3.5 * 2) * px,
                height: (16 - 3 - 3.5 * 2) * px,
                decoration: BoxDecoration(color: c.brandFg, shape: BoxShape.circle),
              ),
            ),
    );
  }
}

/// 多選的白勾：4×8、右邊與下面兩條 2 的線，轉 45 度（`.ask-mark.is-checkbox::after`）；[scale] 是 CSS 像素乘多少。
class _Tick extends CustomPainter {
  _Tick(this.color, [this.scale = 1]);

  final Color color;
  final double scale;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 2
      ..style = PaintingStyle.stroke;
    // 方框裡面（扣掉 1.5 的框）：左 4.5、上 1.5，寬 4、高 8，以中心轉 45 度。
    canvas.save();
    canvas.scale(scale);
    canvas.translate(4.5 + 2, 1.5 + 4);
    canvas.rotate(0.7853981633974483);
    final path = Path()
      ..moveTo(1, -4)
      ..lineTo(1, 3)
      ..lineTo(-2, 3);
    canvas.drawPath(path, paint);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_Tick old) => old.color != color || old.scale != scale;
}

/// 等你處理的卡片外框（會話頁的批准與提問、團隊裡成員的批准與提問共用）：面板底色、琥珀色的細邊與輕微的陰影。整頁只有它需要
/// 處理，用邊框的顏色分出來就夠了。
///
/// 受保護的畫面（網頁端 `.chat-approval` 寫 data-protected，docs/extensions/security.md 的 S-09）：裡面的按鈕照核心的樣子，
/// 主題的 theme.css 碰不到。
class WaitingFrame extends StatelessWidget {
  const WaitingFrame({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = _px(context);
    final shadows = TapTheme.of(context).shadows;
    return ThemeProtected(
      child: Semantics(
        container: true,
        liveRegion: true,
        explicitChildNodes: true,
        child: Container(
          padding: EdgeInsets.fromLTRB(
            chatOutset(context) - px,
            14 * px,
            chatOutset(context) - px,
            (UiScale.mobileOf(context) ? 14 : 16) * px,
          ),
          decoration: BoxDecoration(
            color: c.panelBg,
            borderRadius: BorderRadius.circular(TapSizes.radiusLg * 13 / 12 * px),
            // 邊框是冷灰的主題照色相混色會繞經粉紅，看起來像出錯：在 oklab 裡混。
            border: Border.all(
              color: mix(c.warning, 0.6, c.borderStrong, space: MixSpace.oklab),
              width: px,
            ),
            boxShadow: scaledShadows(shadows.shadowFloat, px),
          ).withInset(scaledShadows(shadows.floatInset, px)),
          child: child,
        ),
      ),
    );
  }
}

/// 等你處理的卡片的標題列：琥珀圓點與「等待批准」「等待回答」，右邊是原因（長的換行，不截斷：批准之前要看得到完整的對象）。
class WaitingTitle extends StatelessWidget {
  const WaitingTitle({super.key, required this.title, required this.label, this.reason});

  final String title;

  /// 讀屏讀的名稱（帶上是哪個 CLI）。
  final String label;
  final String? reason;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = _px(context);
    return Semantics(
      label: label,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: EdgeInsets.only(top: 6 * px, right: 7 * px),
            child: Container(
              width: 8 * px,
              height: 8 * px,
              decoration: BoxDecoration(color: c.warning, shape: BoxShape.circle),
            ),
          ),
          ExcludeSemantics(
            child: Text(
              title,
              style: TapText.sans(13.5 * px, height: 20 * px, weight: FontWeight.w600, color: c.fg),
            ),
          ),
          if (reason != null) ...[
            SizedBox(width: 16 * px),
            Expanded(
              child: Text(
                reason!,
                textAlign: TextAlign.right,
                style: TapText.sans(12 * px, height: 20 * px, color: c.mutedFg),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
