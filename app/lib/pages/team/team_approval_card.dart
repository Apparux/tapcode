// 團隊群聊內嵌的就地審批卡片：左側強調邊、命令與內容的預覽框（一鍵複製、長的可以展開），按鈕、「拒绝并说明…」與提問的作答
// 跟會話頁的等你卡片（pages/session/approval.dart）用同一套零件與文字：
// - 權限請求：允许、本会话都允许、拒绝、拒绝并说明…，「在终端里选」放最後；送出時被按的那一顆轉圈。
// - Claude Code 的提問（AskUserQuestion）：照會話頁的 [QuestionForm] 選答案、提交回答、不回答、在终端里答。
// - 在終端裡替你選的提問（Codex，`drive`）：要讀那個會話的終端畫面才選得了，卡片列出題目，給「进入会话回答」。
// - 終端畫面審批（agy）：照畫面原文列出原生選項，寫入設定文件的那一項按了先在卡片上確認；能不能說明、能不能
//   跳過照畫面；終端只顯示部分內容時標出來；結果未確認的（`uncertain`）寫成待在终端确认，不寫成已允许或已拒绝。
// 按下之後走哪一條路由團隊頁照 logic/approval_flow.dart 的 `approvalPlan` 決定（跟會話頁同一份）。顏色都照主題（終端的命令
// 框照 --term-*，跟會話頁的命令區塊一樣）。
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../api/models.dart' show Approval, ApprovalOption, ApprovalQuestion;
import '../../logic/approval_flow.dart' show ApprovalDecide, Decision, optionDecision;
import '../../logic/team.dart';
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/metric_cards.dart' show MetricPill, MetricTone;
import '../../ui/no_select_tap.dart';
import '../../ui/shell_text.dart';
import '../../ui/theme_part.dart' show ThemeProtected;
import '../session/addon_field.dart' show FieldAddons;
import '../session/approval.dart'
    show
        ApprovalActions,
        ApprovalFields,
        ApprovalRule,
        DenyNote,
        QuestionForm,
        persistNotice,
        screenDetailHint,
        sessionRuleTail;
import '../session/composer.dart' show agentName;

/// 卡片上按下的決定（跟會話頁同一個型別，見 logic/approval_flow.dart 的 [ApprovalDecide]）。
typedef TeamApprovalDecide = ApprovalDecide;

class TeamApprovalCard extends StatefulWidget {
  const TeamApprovalCard({
    super.key,
    required this.event,
    required this.agent,
    required this.approving,
    required this.onDecide,
    required this.onOpenSession,
    this.fieldAddons,
    this.screenAnswerable = true,
  });

  final TeamEvent event;

  /// 成員的 CLI（說明欄的「拒绝并告诉 X 该怎么做」、決定走哪一條路）。
  final String agent;

  /// 正在送出的是哪一顆（`allow`、`allowSession`、`deny`、`explain`、`answer`、`terminal`）；沒在送是 null。
  final String? approving;

  /// 交回決定；沒有會話或請求 ID（舊的事件）時是 null，不放按鈕。
  final TeamApprovalDecide? onDecide;

  /// 進入成員的會話（在終端裡替你選的提問在那裡回答）。
  final VoidCallback? onOpenSession;

  /// 「其他」與「拒绝并说明」欄位上的插件（繁體轉換），照會話頁的接法。
  final FieldAddons? fieldAddons;

  /// 這一頁能不能直接作答終端畫面審批（agy）：要帶統籌會話的輸入權，獨立的團隊頁沒有統籌會話的串流，改成進入會話處理。
  final bool screenAnswerable;

  @override
  State<TeamApprovalCard> createState() => _TeamApprovalCardState();
}

class _TeamApprovalCardState extends State<TeamApprovalCard> {
  var _copied = false;
  var _explaining = false;

  /// 終端畫面審批上按了要寫入設定文件的那一項，等你再確認一次（選項的序號）。
  int? _confirmPersist;
  Timer? _copiedTimer;

  /// 說明欄（拒绝并说明）那一塊：展開時、鍵盤升起時捲到看得見。
  final _note = GlobalKey();

  /// 上一次的鍵盤高度（看鍵盤是不是正在升起）。
  double _insets = 0;

  @override
  void dispose() {
    _copiedTimer?.cancel();
    super.dispose();
  }

  TapIcon _toolIcon(String tool, bool command) {
    final lower = tool.toLowerCase();
    if (command) return TapIcon.squareTerminal;
    if (lower.contains('edit') || lower.contains('write') || lower.contains('file') || lower.contains('patch')) {
      return TapIcon.pencil;
    }
    return TapIcon.shieldQuestion;
  }

  void _copy(String text) {
    if (text.isEmpty) return;
    unawaited(Clipboard.setData(ClipboardData(text: text)));
    setState(() => _copied = true);
    _copiedTimer?.cancel();
    _copiedTimer = Timer(const Duration(milliseconds: 1500), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 說明欄開著、鍵盤正在升起（團隊頁跟著讓出鍵盤的高，時間線變矮）：每一格把說明欄與「拒绝并发送」留在看得見的地方。
    // 會話頁的對話清單從底部排起，不必這樣做；團隊頁的時間線從頂端排起，不跟著的話它們被輸入卡蓋住。
    final insets = MediaQuery.viewInsetsOf(context).bottom;
    final rising = insets > _insets;
    _insets = insets;
    if (_explaining && rising) _reveal();
  }

  /// 把說明欄捲到看得見（只捲到它的底邊剛好露出，不捲過頭）。
  void _reveal() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final target = _note.currentContext;
      if (!mounted || target == null) return;
      Scrollable.ensureVisible(target, alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd);
    });
  }

  void _toggleExplain() {
    setState(() => _explaining = !_explaining);
    if (_explaining) _reveal();
  }

  @override
  void didUpdateWidget(TeamApprovalCard old) {
    super.didUpdateWidget(old);
    // 帶說明的拒絕送出了（不再轉圈）：說明欄收起。
    if (old.approving == 'explain' && widget.approving == null && widget.event.approvalResolved) _explaining = false;
  }

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    final ev = widget.event;
    final approval = ev.approval;
    final questions = ev.approvalQuestions;
    final asking = questions.isNotEmpty;
    final tool = ev.approvalTool ?? '权限请求';
    final summary = (ev.approvalSummary ?? '').trim();

    if (ev.approvalResolved) {
      return _buildResolved(c, k, dark, tool, summary, asking);
    }

    final accent = asking ? c.brand : c.warning;
    final name = agentName(widget.agent);

    // 終端畫面審批但這一頁帶不了輸入權：列出內容，給「进入会话处理」，不直接作答。
    final handOff = approval != null && approval.screen && !widget.screenAnswerable && widget.onDecide != null;
    final children = <Widget>[
      if (handOff) ...[
        if (asking)
          for (final question in questions) _QuestionTitle(question.question)
        else
          ?_body(context, c, k, tool, summary),
        if (!asking && approval.fields.isNotEmpty) ApprovalFields(approval.fields, warning: approval.sandboxBypass),
        if (!asking) ?screenDetailHint(approval),
        const ApprovalRule(text: '此请求需要在统筹会话或成员会话中处理。'),
        Align(
          alignment: Alignment.centerLeft,
          child: TapButton(label: '进入会话处理', small: true, primary: true, onPressed: widget.onOpenSession),
        ),
      ] else if (asking)
        ..._question(c, k, questions)
      else ...[
        ?_body(context, c, k, tool, summary),
        // 參數表（沙箱外執行的「执行环境」用琥珀色警示，跟會話頁的審批卡一樣）。
        if (approval != null && approval.fields.isNotEmpty)
          ApprovalFields(approval.fields, warning: approval.sandboxBypass),
        if (approval != null) ?screenDetailHint(approval),
        if ((ev.approvalSessionRule ?? '').trim().isNotEmpty)
          ApprovalRule(
            spans: [
              TextSpan(text: approval?.screen ?? false ? '在本会话始终允许的选项会在这个会话里加上：' : '「本会话都允许」会在这个会话里加上：'),
              TextSpan(text: ev.approvalSessionRule!.trim(), style: TapText.mono(10.6786)),
              TextSpan(text: sessionRuleTail(approval?.sandboxBypass ?? false)),
            ],
          ),
        if (widget.onDecide != null && approval != null)
          ...(approval.screen
              ? approval.options.any((option) => optionDecision(option) != null)
                    ? _screenActions(name, approval)
                    // 認不出任何選項的語意：通用的允許、拒絕後端一定拒絕，只給「在终端里选」。
                    : [
                        const ApprovalRule(text: '请在终端中查看并选择。'),
                        ApprovalActions(
                          buttons: const [],
                          terminal: '在终端里选',
                          onTerminal: () => widget.onDecide!(Decision.terminal),
                        ),
                      ]
              : _actions(name, approval)),
      ],
    ];

    // 對齊核心審批卡（pages/session/approval.dart）：包 ThemeProtected 阻擋 theme.css，
    // 採 panelBg 浮卡、中性細框、左側 3.5px 語意豎條（Stack + ClipRRect）與主題浮層陰影。
    final outerRadius = TapSizes.radiusLg * k;
    return ThemeProtected(
      child: Semantics(
        container: true,
        liveRegion: true,
        explicitChildNodes: true,
        child: Container(
          decoration: BoxDecoration(
            color: c.panelBg,
            border: Border.all(color: c.border, width: k),
            borderRadius: BorderRadius.circular(outerRadius),
            boxShadow: scaledShadows(theme.shadows.shadowFloat, k),
          ).withInset(scaledShadows(theme.shadows.floatInset, k)),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(innerRadius(outerRadius, k)),
            child: Stack(
              fit: StackFit.passthrough,
              children: [
                Padding(
                  padding: EdgeInsets.fromLTRB(16 * k, 12 * k, 14 * k, 13 * k),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    spacing: 10 * k,
                    children: [_header(c, k, dark, accent, name, tool, summary, asking), ...children],
                  ),
                ),
                Positioned(
                  left: 0,
                  top: 0,
                  bottom: 0,
                  width: 3.5 * k,
                  child: IgnorePointer(
                    child: DecoratedBox(decoration: BoxDecoration(color: accent)),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 標題列：左側圓角微底圖示＋標題與工具摘要，右側精簡狀態微膠囊（待批准／需回答）。
  Widget _header(
    TapColors c,
    double k,
    bool dark,
    Color accent,
    String name,
    String tool,
    String summary,
    bool asking,
  ) {
    final command = _isCommand();
    final iconBg = mix(accent, dark ? 0.18 : 0.12, c.surface, space: MixSpace.oklab);
    return Row(
      spacing: 8 * k,
      children: [
        Container(
          width: 24 * k,
          height: 24 * k,
          decoration: BoxDecoration(color: iconBg, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
          alignment: Alignment.center,
          child: TapIconView(
            asking ? TapIcon.messageCircleQuestion : _toolIcon(tool, command),
            size: 14 * k,
            color: accent,
          ),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 1 * k,
            children: [
              Text(
                asking ? '$name 在问你' : '$name 在等你批准',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(12.2, height: 16.5, weight: FontWeight.w700, color: c.fg),
              ),
              // 摘要照原文完整換行，不省略截斷。
              if (!asking)
                Text(
                  summary.isEmpty ? tool : '$tool · $summary',
                  style: TapText.mono(10.8, height: 15.0, color: c.fg2),
                ),
            ],
          ),
        ),
        ExcludeSemantics(
          child: MetricPill(
            text: asking ? '需回答' : '待批准',
            tone: asking ? MetricTone.brand : MetricTone.warning,
            compact: true,
          ),
        ),
      ],
    );
  }

  /// 命令（照語法上色、終端的底）：後端帶了 detailKind 時照它，舊的事件照工具名稱猜。
  bool _isCommand() {
    final kind = widget.event.approvalDetailKind;
    if (kind != null) return kind == 'command';
    final lower = (widget.event.approvalTool ?? '').toLowerCase();
    return lower == 'bash' || lower.contains('shell') || lower.contains('command');
  }

  /// 命令與內容的預覽框：上面一條小工具列（種類、複製），內容完整顯示；很長時在框裡捲動，不省略截斷。
  Widget? _body(BuildContext context, TapColors c, double k, String tool, String summary) {
    final detail = (widget.event.approvalDetail ?? '').trim();
    final text = detail.isNotEmpty ? detail : summary;
    if (text.isEmpty) return null;
    final command = _isCommand();
    final kind = widget.event.approvalDetailKind;
    final dark = TapTheme.of(context).dark;
    // 命令預覽框改用主題的暖色程式碼區塊變數（--code-bg / --code-border / --code-fg），其餘內容採次級底色與外卡區隔。
    final bg = command ? c.codeBg : (dark ? c.bg : c.surface);
    final border = command ? c.codeBorder : c.border;
    final fg = command ? c.codeFg : c.fg2;
    final barBg = mix(fg, 0.06, bg);
    final barFg = mix(fg, 0.6, bg);
    final style = TapText.mono(11.4, height: 17.5, color: fg);
    final Widget content;
    if (command) {
      content = Text.rich(
        // 照會話頁的命令區塊（approval.dart 的 _Detail），前面不加「$ 」。
        TextSpan(children: shellSpans(text, c, code: true)),
        style: style,
      );
    } else if (kind == 'diff') {
      content = Text.rich(
        TextSpan(
          children: [
            for (final line in text.split('\n'))
              TextSpan(
                text: '$line\n',
                style: TextStyle(
                  color: line.startsWith('+ ')
                      ? c.success
                      : line.startsWith('- ')
                      ? c.destructive
                      : c.mutedFg,
                ),
              ),
          ],
        ),
        style: style,
      );
    } else {
      content = Text(text, style: style);
    }
    final label = command ? 'shell' : (kind == 'diff' ? 'diff' : tool.toLowerCase());
    return Container(
      decoration: BoxDecoration(
        color: bg,
        border: Border.all(color: border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(innerRadius(TapSizes.radiusMd * k, k)),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 4.5 * k),
              decoration: BoxDecoration(
                color: barBg,
                border: Border(
                  bottom: BorderSide(color: border, width: k),
                ),
              ),
              child: Row(
                children: [
                  Text(
                    label,
                    style: TapText.mono(10.2, height: 14.0, weight: FontWeight.w500, color: barFg),
                  ),
                  const Spacer(),
                  FocusTap(
                    onTap: () => _copy(text),
                    radius: TapSizes.radiusSm * k,
                    unit: k,
                    child: Semantics(
                      button: true,
                      label: _copied ? '已复制' : '复制',
                      excludeSemantics: true,
                      child: NoSelectTap(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => _copy(text),
                        child: Padding(
                          padding: EdgeInsets.symmetric(horizontal: 4 * k, vertical: 2 * k),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            spacing: 4 * k,
                            children: [
                              TapIconView(
                                _copied ? TapIcon.check : TapIcon.copy,
                                size: 11.5 * k,
                                color: _copied ? c.success : barFg,
                              ),
                              Text(
                                _copied ? '已复制' : '复制',
                                style: TapText.sans(10.6, height: 14.5, color: _copied ? c.success : barFg),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: 320 * k),
              child: SingleChildScrollView(
                padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8.5 * k),
                child: content,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 權限請求的按鈕：照會話頁（approval.dart 的 `_actions`）。
  List<Widget> _actions(String name, Approval approval) {
    final decide = widget.onDecide!;
    final approving = widget.approving;
    final busy = approving != null;
    final rule = (widget.event.approvalSessionRule ?? '').trim();
    final k = cssPx(context);
    Widget button(
      String label,
      String key,
      VoidCallback onTap, {
      bool primary = false,
      bool danger = false,
      bool pressed = false,
    }) => TapButton(
      label: label,
      small: true,
      block: true,
      leading: 1.55,
      primary: primary,
      quietDanger: danger,
      pressed: pressed,
      busy: approving == key,
      icon: primary ? TapIcon.check : null,
      iconSize: 14 * k,
      iconStroke: 2,
      gap: 5 * k,
      onPressed: busy ? null : onTap,
    );
    return [
      ApprovalActions(
        buttons: [
          button('允许', 'allow', () => decide(Decision.allow), primary: true),
          if (rule.isNotEmpty) button('本会话都允许', 'allowSession', () => decide(Decision.allowSession)),
          button('拒绝', 'deny', () => decide(Decision.deny), danger: true),
          if (!approval.screen || approval.supportsAmend)
            button('拒绝并说明…', 'explain-open', _toggleExplain, pressed: _explaining),
        ],
        terminal: '在终端里选',
        onTerminal: () => decide(Decision.terminal),
      ),
      if (_explaining)
        DenyNote(
          key: _note,
          addons: widget.fieldAddons,
          agent: name,
          busy: busy,
          sending: approving == 'explain',
          onSend: (text) => decide(Decision.deny, message: text),
          onClose: () => setState(() => _explaining = false),
        ),
    ];
  }

  /// 終端畫面審批的按鈕：照會話頁（approval.dart 的 `_screenActions`），畫面原文的選項、寫入設定文件的確認、面板支援時才有
  /// 「拒绝并说明…」。
  List<Widget> _screenActions(String name, Approval approval) {
    final decide = widget.onDecide!;
    final approving = widget.approving;
    final busy = approving != null;
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final choices = <({ApprovalOption option, Decision decision})>[
      for (final option in approval.options)
        if (optionDecision(option) case final decision?) (option: option, decision: decision),
    ];
    final primary = choices.where((choice) => choice.option.role == 'allow').firstOrNull?.option.index;
    final confirming = choices.where((choice) => choice.option.index == _confirmPersist).firstOrNull?.option;
    Widget button(
      String label,
      String key,
      VoidCallback onTap, {
      bool primary = false,
      bool danger = false,
      bool pressed = false,
    }) => TapButton(
      label: label,
      small: true,
      block: true,
      leading: 1.55,
      primary: primary,
      quietDanger: danger,
      pressed: pressed,
      busy: approving == key,
      icon: primary ? TapIcon.check : null,
      iconSize: 14 * k,
      iconStroke: 2,
      gap: 5 * k,
      onPressed: busy ? null : onTap,
    );
    return [
      ApprovalActions(
        buttons: [
          for (final (:option, :decision) in choices)
            button(
              option.persist ? '${option.label}（写入设置文件）' : option.label,
              'option:${option.index}',
              option.persist
                  ? () => setState(() => _confirmPersist = _confirmPersist == option.index ? null : option.index)
                  : () => decide(decision, option: option.index),
              primary: option.index == primary,
              danger: decision == Decision.deny,
              pressed: option.persist && _confirmPersist == option.index,
            ),
          if (approval.supportsAmend) button('拒绝并说明…', 'explain-open', _toggleExplain, pressed: _explaining),
        ],
        terminal: '在终端里选',
        onTerminal: () => decide(Decision.terminal),
      ),
      if (confirming != null)
        Container(
          padding: EdgeInsets.fromLTRB(10 * k, 8 * k, 10 * k, 8 * k),
          decoration: BoxDecoration(
            color: mix(c.warning, 0.08, c.surface, space: MixSpace.oklab),
            borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
            border: Border.all(
              color: mix(c.warning, 0.3, c.border, space: MixSpace.oklab),
              width: k,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8 * k,
            children: [
              Text(
                persistNotice(confirming, name, sandbox: approval.sandboxBypass),
                style: TapText.sans(11.6071, height: 18, color: c.fg),
              ),
              Wrap(
                spacing: 8 * k,
                runSpacing: 6 * k,
                children: [
                  TapButton(
                    label: '确认写入设置文件',
                    small: true,
                    primary: true,
                    leading: 1.55,
                    busy: approving == 'option:${confirming.index}',
                    onPressed: busy
                        ? null
                        : () => decide(optionDecision(confirming)!, option: confirming.index, persist: true),
                  ),
                  TapButton(
                    label: '取消',
                    small: true,
                    leading: 1.55,
                    onPressed: busy ? null : () => setState(() => _confirmPersist = null),
                  ),
                ],
              ),
            ],
          ),
        ),
      if (_explaining)
        DenyNote(
          key: _note,
          addons: widget.fieldAddons,
          agent: name,
          busy: busy,
          sending: approving == 'explain',
          onSend: (text) => decide(Decision.deny, message: text),
          onClose: () => setState(() => _explaining = false),
        ),
    ];
  }

  /// 提問：會話頁的作答表單；在終端裡替你選的（Codex）列出題目，給「进入会话回答」。
  List<Widget> _question(TapColors c, double k, List<ApprovalQuestion> questions) {
    final decide = widget.onDecide;
    if (decide == null) return [for (final question in questions) _QuestionTitle(question.question)];
    if (widget.event.approvalDrive) {
      return [
        for (final question in questions) _QuestionTitle(question.question),
        const ApprovalRule(text: '这个问题需要在成员的会话里作答，作答后将自动在终端中选择。'),
        Align(
          alignment: Alignment.centerLeft,
          child: TapButton(label: '进入会话回答', small: true, primary: true, onPressed: widget.onOpenSession),
        ),
      ];
    }
    final approval = widget.event.approval;
    final screen = approval?.screen ?? false;
    return [
      QuestionForm(
        key: ValueKey(approval?.screenFingerprint ?? widget.event.approvalId),
        addons: widget.fieldAddons,
        questions: questions,
        busy: widget.approving != null,
        sending: widget.approving == 'answer',
        skippable: !screen || approval!.skippable,
        exclusiveOther: screen,
        onAnswer: (answers) => decide(Decision.answer, answers: answers),
        onSkip: () => decide(Decision.deny),
        onTerminal: () => decide(Decision.terminal),
      ),
    ];
  }

  Widget _buildResolved(TapColors c, double k, bool dark, String tool, String summary, bool asking) {
    final decision = widget.event.approvalDecision;
    final denied = decision == 'deny';
    // 後端在每種收場都寫下結果：終端裡選的、失效的（會話結束、逾時）也標成已處理。
    final label = switch (decision) {
      'allow' => '已允许此操作',
      'allowSession' => '已在本会话允许同类操作',
      'deny' when asking => '已拒绝回答',
      'deny' => '已拒绝此权限请求',
      'answer' => '已回答提问',
      'terminal' => '已在终端中处理',
      'expired' => '请求已失效',
      // 送出了最後一鍵、但沒等到畫面離開：不知道成員那邊選成了什麼。
      'uncertain' => '待在终端确认',
      _ => '已处理',
    };
    final uncertain = decision == 'uncertain';
    // 沒在這裡決定的（終端裡選的、失效的）用說明灰，不寫成允許的綠色；結果未確認的用警示色。
    final neutral = decision == null || decision == 'terminal' || decision == 'expired';
    final tone = denied
        ? c.destructive
        : uncertain
        ? c.warning
        : neutral
        ? c.mutedFg
        : c.success;
    final pillTone = denied
        ? MetricTone.destructive
        : uncertain
        ? MetricTone.warning
        : neutral
        ? MetricTone.neutral
        : MetricTone.success;
    final reason = widget.event.approvalDecisionMessage;
    final firstQuestion = widget.event.approvalQuestions.firstOrNull?.question;

    return Container(
      padding: EdgeInsets.symmetric(horizontal: 11 * k, vertical: 8.5 * k),
      decoration: BoxDecoration(
        color: c.surface,
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          Row(
            spacing: 8 * k,
            children: [
              Container(
                width: 20 * k,
                height: 20 * k,
                decoration: BoxDecoration(
                  color: mix(tone, dark ? 0.18 : 0.12, c.surface, space: MixSpace.oklab),
                  borderRadius: BorderRadius.circular(TapSizes.radiusXs * k),
                ),
                alignment: Alignment.center,
                child: TapIconView(
                  denied
                      ? TapIcon.shieldOff
                      : neutral || uncertain
                      ? TapIcon.shieldQuestion
                      : TapIcon.shieldCheck,
                  size: 12 * k,
                  color: tone,
                ),
              ),
              Container(
                padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 1 * k),
                decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusXs * k)),
                child: Text(
                  tool,
                  style: TapText.mono(10.2, weight: FontWeight.w600, color: c.fg2),
                ),
              ),
              Expanded(
                // 已處理的卡也照原文換行，不省略。
                child: Text(
                  asking ? (firstQuestion ?? summary) : summary,
                  style: asking ? TapText.sans(11.4, color: c.mutedFg) : TapText.mono(11.0, color: c.mutedFg),
                ),
              ),
              MetricPill(text: label, tone: pillTone, compact: true),
            ],
          ),
          if (uncertain)
            Row(
              spacing: 8 * k,
              children: [
                Expanded(
                  child: Text('结果未确认，请在终端中查看。', style: TapText.sans(11.2, height: 16.5, color: c.fg2)),
                ),
                if (widget.onOpenSession != null)
                  TapButton(label: '进入会话查看', small: true, onPressed: widget.onOpenSession),
              ],
            ),
          if (reason != null && reason.isNotEmpty)
            Container(
              padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 5 * k),
              decoration: BoxDecoration(
                color: c.bg,
                border: Border(
                  left: BorderSide(color: mix(c.destructive, 0.45, c.border), width: 2.5 * k),
                ),
              ),
              child: Text('说明：$reason', style: TapText.sans(11.2, height: 16.5, color: c.fg2)),
            ),
        ],
      ),
    );
  }
}

/// 題目只有文字（在終端裡作答的提問、沒有按鈕的舊事件）。
class _QuestionTitle extends StatelessWidget {
  const _QuestionTitle(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return Text(
      text,
      style: TapText.sans(12.0714, height: 18.7, weight: FontWeight.w600, color: c.fg),
    );
  }
}
