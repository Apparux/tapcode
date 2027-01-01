// 目標（參考 Codex Remote 的 Goal：計畫解決怎麼做，目標解決做到什麼程度才算完成）：對話上方置頂一行，寫著目標與確認了
// 幾條完成條件；點開列出條件（你打勾才算完成，Tap-Code 不自己判斷）、輔助證據（現在改了幾個檔案、最近一輪的測試、CLI 的
// 任務進度），與「编辑」「放进输入框」「交付卡」。沒有設定目標時是自動目標（logic/review.dart 的 planGoal）：目標是 CLI
// 這份任務清單開始時你的提問，完成條件是 CLI 的任務，CLI 做完一項自動打勾（不能手動勾）；「设为我的目标」照它填好設定
// 目標的面板。
// 對應 web/src/Goal.tsx 的 GoalBar、GoalDetails、GoalChecks、GoalSheet 與 review.css 的 .goal-*；數字照網頁端量的
// （app/tool/spec/measure.mjs 的 status-goal* 情境，手機 402×874）。終端畫面右上角的「目标 1/3」是 [GoalChip]（點開是同一份
// 內容）；交付卡的勾選（ResultPanel 的 GoalChecks）在右側欄。
import 'dart:async';
import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart';

import '../../api/models.dart' show Goal, GoalCondition;
import '../../logic/review.dart';
import '../../logic/turn_result.dart' show TestCounts, TestStatus, testLabel;
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/cursor_blink.dart';
import '../../ui/float_portal.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/sheet.dart';
import '../../ui/theme_part.dart';
import '../../ui/ui_scale.dart';
import '../../ui/view_prefs.dart' show ChatColumn;

/// 目標旁邊的輔助證據（都是頁面已經有的資料；不拿來自動打勾）：工作區（git）現在改了幾個檔案、最近做完的一輪的測試
/// 結論與統計、CLI 自己的任務清單（自動目標的條件就是任務，不重複）。
typedef GoalEvidence = ({int? files, TestStatus? tests, TestCounts? counts, ({int done, int total})? tasks});

/// 對話上方置頂的一行（`.goal-bar`）：目標與確認了幾條，點開是 [GoalDetails]（浮在對話上面，不推動底下的對話；點外面、
/// 按 Esc 收起）。
class GoalBar extends StatefulWidget {
  const GoalBar({
    super.key,
    required this.goal,
    required this.evidence,
    required this.onCheck,
    required this.onEdit,
    required this.onSend,
    required this.onResult,
    this.auto = false,
    this.busy = false,
  });

  final Goal goal;

  /// 自動目標（沒有設定目標時，來自 CLI 的任務清單）。
  final bool auto;
  final GoalEvidence evidence;

  /// 正在送出（勾選、改目標）：條件先按不下。
  final bool busy;
  final void Function(String id, bool done) onCheck;

  /// 編輯目標；自動目標是「设为我的目标」（照它填好設定的面板）。
  final VoidCallback onEdit;

  /// 把目標放進輸入卡（你看過再送）。
  final VoidCallback onSend;

  /// 打開最近一輪的交付卡。
  final VoidCallback onResult;

  @override
  State<GoalBar> createState() => _GoalBarState();
}

class _GoalBarState extends State<GoalBar> with SingleTickerProviderStateMixin {
  final _portal = FloatPortalController();
  // 點開（goal-in：淡入、從上面 4 落下，TapMotion.fast）。
  late final _enter = AnimationController(vsync: this, duration: TapMotion.fast);
  final _group = Object();
  var _listening = false;

  bool get _open => _portal.isShowing;

  void _toggle() => _open ? _close() : _show();

  void _show() {
    setState(_portal.show);
    _listen(true);
    _enter.forward(from: 0);
  }

  void _close() {
    if (!_open) return;
    _listen(false);
    setState(_portal.hide);
  }

  void _listen(bool on) {
    if (on == _listening) return;
    _listening = on;
    on
        ? FocusManager.instance.addEarlyKeyEventHandler(_escape)
        : FocusManager.instance.removeEarlyKeyEventHandler(_escape);
  }

  /// Esc 收起；不讓它傳到輸入卡去中斷 CLI。
  KeyEventResult _escape(KeyEvent event) {
    if (event.logicalKey != LogicalKeyboardKey.escape || event is KeyUpEvent) return KeyEventResult.ignored;
    _close();
    return KeyEventResult.handled;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 會話切走了（保持掛載、不在眼前）：收起。
    if (!TickerMode.valuesOf(context).enabled && _open) WidgetsBinding.instance.addPostFrameCallback((_) => _close());
  }

  @override
  void dispose() {
    _listen(false);
    _enter.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final px = cssPx(context);
    // `.goal-bar`：跟對話欄同寬（`width: var(--column)`，`--column` 是 min(100%, …)：手機上就是整個寬）、置中；上面 6、
    // 左右 16。點開的面板照這一塊的範圍擺。
    return Align(
      alignment: Alignment.topCenter,
      heightFactor: 1,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: ChatColumn.of(context) ?? double.infinity),
        // 那一行與點開的面板是一組（網頁端面板在 `.goal-bar` 裡、緊接在那一行後面）：Tab 從那一行進面板，走完才到對話；
        // 面板浮在對話上面，不分組的話照位置會跟底下的對話交錯。
        child: FocusTraversalGroup(
          child: FloatPortal.layoutBuilder(
            controller: _portal,
            onPop: _close,
            overlayChildBuilder: _layer,
            child: TapRegion(
              groupId: _group,
              child: Padding(
                padding: EdgeInsets.fromLTRB(16 * px, 6 * px, 16 * px, 0),
                child: _GoalLine(goal: widget.goal, auto: widget.auto, open: _open, onTap: _toggle),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _layer(BuildContext context, OverlayChildLayoutInfo info) {
    final px = cssPx(context);
    final anchor = MatrixUtils.transformRect(info.childPaintTransform, Offset.zero & info.childSize);
    final overlay = info.overlaySize;
    final media = MediaQuery.of(context);
    final top = anchor.bottom + 6 * px;
    // 最高 min(70vh, 520)，也不超出看得到的範圍（鍵盤打開時）；內容多時在框裡捲動。
    final room = media.size.height - media.viewInsets.bottom - top - 8;
    final maxHeight = math.max(120.0, math.min(math.min(overlay.height * 0.7, 520 * px), room));
    final curve = CurvedAnimation(parent: _enter, curve: tapEase);
    return Positioned(
      left: anchor.left + 16 * px,
      top: top,
      width: math.max(0.0, anchor.width - 32 * px),
      child: TapRegion(
        groupId: _group,
        onTapOutside: (_) => _close(),
        child: FadeTransition(
          opacity: curve,
          child: AnimatedBuilder(
            animation: curve,
            builder: (context, child) => Transform.translate(offset: Offset(0, -4 * (1 - curve.value)), child: child),
            child: Semantics(
              container: true,
              explicitChildNodes: true,
              scopesRoute: true,
              namesRoute: true,
              label: '目标与完成条件',
              child: Container(
                constraints: BoxConstraints(maxHeight: maxHeight),
                decoration: BoxDecoration(
                  color: TapTheme.colorsOf(context).surface,
                  border: Border.all(color: TapTheme.colorsOf(context).border),
                  borderRadius: BorderRadius.circular(TapSizes.radiusLg),
                  boxShadow: scaledShadows(TapTheme.of(context).shadows.shadowFloat, px),
                ).withInset(scaledShadows(TapTheme.of(context).shadows.floatInset, px)),
                child: SingleChildScrollView(
                  padding: EdgeInsets.symmetric(horizontal: 16 * px, vertical: 14 * px),
                  child: GoalDetails(
                    goal: widget.goal,
                    auto: widget.auto,
                    evidence: widget.evidence,
                    busy: widget.busy,
                    onCheck: widget.onCheck,
                    onEdit: widget.onEdit,
                    onSend: widget.onSend,
                    onResult: widget.onResult,
                    close: _close,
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

/// 終端畫面右上角的「目标 1/3」（GoalChip，`.goal-chip`）：終端畫面看不到對話上方的目標，浮在終端右上角，點開是同一份
/// 內容（[GoalDetails]），往下冒、靠右（`.goal-panel.is-pop`：寬 min(420, 畫面寬 − 24)）。膠囊高 30、圓的，浮起的陰影；
/// 手機上不寫「目标」兩個字，只有靶心與確認了幾條（都確認了是綠色）。
/// 跟網頁端不同：網頁端的面板靠著膠囊的右緣，手機上左邊超出畫面 2；這裡左邊至少留 12。
class GoalChip extends StatefulWidget {
  const GoalChip({
    super.key,
    required this.goal,
    required this.evidence,
    required this.onCheck,
    required this.onEdit,
    required this.onSend,
    required this.onResult,
    this.auto = false,
    this.busy = false,
  });

  final Goal goal;
  final bool auto;
  final GoalEvidence evidence;
  final bool busy;
  final void Function(String id, bool done) onCheck;
  final VoidCallback onEdit;
  final VoidCallback onSend;
  final VoidCallback onResult;

  @override
  State<GoalChip> createState() => _GoalChipState();
}

class _GoalChipState extends State<GoalChip> with SingleTickerProviderStateMixin {
  final _portal = FloatPortalController();
  late final _enter = AnimationController(vsync: this, duration: TapMotion.fast);
  final _group = Object();
  var _listening = false;

  bool get _open => _portal.isShowing;

  void _toggle() {
    if (_open) {
      _close();
      return;
    }
    setState(_portal.show);
    _listen(true);
    _enter.forward(from: 0);
  }

  void _close() {
    if (!_open) return;
    _listen(false);
    setState(_portal.hide);
  }

  void _listen(bool on) {
    if (on == _listening) return;
    _listening = on;
    on
        ? FocusManager.instance.addEarlyKeyEventHandler(_escape)
        : FocusManager.instance.removeEarlyKeyEventHandler(_escape);
  }

  KeyEventResult _escape(KeyEvent event) {
    if (event.logicalKey != LogicalKeyboardKey.escape || event is KeyUpEvent) return KeyEventResult.ignored;
    _close();
    return KeyEventResult.handled;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!TickerMode.valuesOf(context).enabled && _open) WidgetsBinding.instance.addPostFrameCallback((_) => _close());
  }

  @override
  void dispose() {
    _listen(false);
    _enter.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final theme = TapTheme.of(context);
    final px = cssPx(context);
    final (:done, :total) = goalProgress(widget.goal);
    final finished = total > 0 && done == total;
    final style = TapText.sans(11.6071, height: 17.4107, color: c.fg2);
    // 膠囊與點開的面板一組（同 GoalBar）；膠囊用 Tab 移得到、Enter／空白鍵點開，外框是圓的。
    return FocusTraversalGroup(
      child: FloatPortal.layoutBuilder(
        controller: _portal,
        onPop: _close,
        overlayChildBuilder: _layer,
        child: TapRegion(
          groupId: _group,
          child: FocusTap(
            onTap: _toggle,
            radius: TapSizes.radiusPill,
            unit: px,
            child: Semantics(
              container: true,
              button: true,
              expanded: _open,
              label: goalLabel(widget.goal, auto: widget.auto),
              excludeSemantics: true,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: _toggle,
                child: Container(
                  height: 30 * px,
                  padding: EdgeInsets.symmetric(horizontal: 10 * px),
                  decoration: BoxDecoration(
                    color: c.surface,
                    border: Border.all(color: c.border, width: px),
                    borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                    boxShadow: theme.shadows.shadowFloat,
                  ).withInset(theme.shadows.floatInset),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 5 * px,
                    children: [
                      TapIconView(TapIcon.target, size: 14, color: c.brand),
                      if (!UiScale.mobileOf(context)) Text(widget.auto ? '自动目标' : '目标', style: style),
                      if (total > 0)
                        Text(
                          '$done/$total',
                          style: style.copyWith(
                            color: finished ? c.success : c.fg,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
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

  Widget _layer(BuildContext context, OverlayChildLayoutInfo info) {
    final c = TapTheme.colorsOf(context);
    final px = cssPx(context);
    final anchor = MatrixUtils.transformRect(info.childPaintTransform, Offset.zero & info.childSize);
    final overlay = info.overlaySize;
    final media = MediaQuery.of(context);
    final width = math.min(420 * px, overlay.width - 24);
    final left = math.max(12.0, anchor.right - width);
    final top = anchor.bottom + 4 * px;
    final room = media.size.height - media.viewInsets.bottom - top - 8;
    final maxHeight = math.max(120.0, math.min(math.min(overlay.height * 0.7, 520 * px), room));
    final curve = CurvedAnimation(parent: _enter, curve: tapEase);
    return Positioned(
      left: left,
      top: top,
      width: width,
      child: TapRegion(
        groupId: _group,
        onTapOutside: (_) => _close(),
        child: FadeTransition(
          opacity: curve,
          child: AnimatedBuilder(
            animation: curve,
            builder: (context, child) => Transform.translate(offset: Offset(0, -4 * (1 - curve.value)), child: child),
            child: Semantics(
              container: true,
              explicitChildNodes: true,
              scopesRoute: true,
              namesRoute: true,
              label: '目标与完成条件',
              child: Container(
                constraints: BoxConstraints(maxHeight: maxHeight),
                decoration: BoxDecoration(
                  color: c.surface,
                  border: Border.all(color: c.border),
                  borderRadius: BorderRadius.circular(TapSizes.radiusLg),
                  boxShadow: scaledShadows(TapTheme.of(context).shadows.shadowFloat, px),
                ).withInset(scaledShadows(TapTheme.of(context).shadows.floatInset, px)),
                child: SingleChildScrollView(
                  padding: EdgeInsets.symmetric(horizontal: 16 * px, vertical: 14 * px),
                  child: GoalDetails(
                    goal: widget.goal,
                    auto: widget.auto,
                    evidence: widget.evidence,
                    busy: widget.busy,
                    onCheck: widget.onCheck,
                    onEdit: widget.onEdit,
                    onSend: widget.onSend,
                    onResult: widget.onResult,
                    close: _close,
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

/// 那一行（`.goal-line`）：靶心（品牌色）、「目标」或「自动目标」、目標（一行，放不下截斷）、確認了幾條（都確認了是
/// 綠色）、往下的箭頭（點開時轉上去）。點開時（與滑鼠移上去時）框混一點品牌色。
class _GoalLine extends StatefulWidget {
  const _GoalLine({required this.goal, required this.auto, required this.open, required this.onTap});

  final Goal goal;
  final bool auto;
  final bool open;
  final VoidCallback onTap;

  @override
  State<_GoalLine> createState() => _GoalLineState();
}

class _GoalLineState extends State<_GoalLine> {
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = cssPx(context);
    final (:done, :total) = goalProgress(widget.goal);
    final finished = total > 0 && done == total;
    // 滑鼠移上去時框混品牌色（`.goal-line:hover`）。只給滑鼠，避免觸控裝置點擊後高亮框色殘留。
    final lit = _over && !UiScale.touchOf(context);
    // 自己一個節點（container）：不然名稱併進外層（對話區「點了收起鍵盤」的那一層），照名稱點會點到外層。
    // 鍵盤（`button.goal-line`）：Tab 移得到、Enter／空白鍵點開或收起，外框跟著 --radius-lg 的圓角、離 2；點開後焦點留在
    // 這一行（網頁端也是），再按 Tab 才進面板。
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusLg,
      unit: px,
      child: Semantics(
        container: true,
        button: true,
        expanded: widget.open,
        label: goalLabel(widget.goal, auto: widget.auto),
        excludeSemantics: true,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _over = true),
          onExit: (_) => setState(() => _over = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: AnimatedContainer(
              duration: TapMotion.fast,
              constraints: BoxConstraints(minHeight: 34 * px),
              padding: EdgeInsets.fromLTRB(12 * px, 0, 10 * px, 0),
              decoration: BoxDecoration(
                color: c.surface,
                border: Border.all(color: lit ? mix(c.brand, 0.35, c.border) : c.border),
                borderRadius: BorderRadius.circular(TapSizes.radiusLg),
              ),
              child: Row(
                spacing: 8 * px,
                children: [
                  TapIconView(TapIcon.target, size: 14, color: c.brand),
                  Text(widget.auto ? '自动目标' : '目标', style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg)),
                  Expanded(
                    child: Text(
                      widget.goal.text,
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      // 網頁端是 550：打包的字型只有整百，照 CSS 的對應取 600。
                      style: TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w600, color: c.fg),
                    ),
                  ),
                  if (total > 0)
                    Container(
                      padding: EdgeInsets.symmetric(horizontal: 7 * px, vertical: 1 * px),
                      decoration: BoxDecoration(
                        color: finished ? mix(c.success, 0.14, const Color(0x00000000)) : c.muted,
                        // 網頁端寫死 999px（不跟著主題的 --radius-pill）。
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        '$done/$total',
                        style: TapText.sans(
                          10.6786,
                          height: 16.0179,
                          color: finished ? c.success : c.mutedFg,
                        ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                      ),
                    ),
                  AnimatedRotation(
                    turns: widget.open ? 0.5 : 0,
                    duration: TapMotion.fast,
                    curve: tapEase,
                    child: TapIconView(TapIcon.chevronDown, size: 14, color: c.mutedFg),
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

/// 點開的內容（`GoalDetails`）：目標全文、完成條件、自動目標的說明、輔助證據、按鈕（按了先收起再做）。
class GoalDetails extends StatelessWidget {
  const GoalDetails({
    super.key,
    required this.goal,
    required this.evidence,
    required this.busy,
    required this.onCheck,
    required this.onEdit,
    required this.onSend,
    required this.onResult,
    required this.close,
    this.auto = false,
  });

  final Goal goal;
  final bool auto;
  final GoalEvidence evidence;
  final bool busy;
  final void Function(String id, bool done) onCheck;
  final VoidCallback onEdit;
  final VoidCallback onSend;
  final VoidCallback onResult;
  final VoidCallback close;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = cssPx(context);
    VoidCallback run(VoidCallback action) => () {
      close();
      action();
    };
    final row = TapText.sans(11.6071, height: 17.4107, color: c.fg2);
    final tests = evidence.tests;
    final counts = evidence.counts;
    final tasks = evidence.tasks;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 12 * px,
      children: [
        Text(
          goal.text,
          style: TapText.sans(13, height: 19.5, weight: FontWeight.w600, color: c.fg),
        ),
        if (goal.conditions.isNotEmpty)
          GoalChecks(goal: goal, busy: busy, auto: auto, onCheck: onCheck)
        else
          Text('尚未设定完成条件。编辑目标并写下完成条件。', style: TapText.sans(11.6071, height: 17.9911, color: c.mutedFg)),
        if (auto)
          Padding(
            padding: EdgeInsets.only(top: 8 * px),
            child: Text(
              '自动生成：目标为这份计划开始时的提问，完成条件为 CLI 的任务清单，CLI 完成一项即自动勾选。如需自行编写并确认条件，请设为你的目标。',
              style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg),
            ),
          ),
        // `.goal-evidence`：上面一條接縫、留 10，一行一項。
        Container(
          padding: EdgeInsets.only(top: 10 * px),
          decoration: BoxDecoration(
            border: Border(top: BorderSide(color: c.border)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 6 * px,
            children: [
              Padding(
                padding: EdgeInsets.only(bottom: 2 * px),
                child: Text(
                  auto ? '辅助证据' : '辅助证据（仅供参考，是否完成由你勾选）',
                  style: TapText.sans(10.6786, height: 16.0179, weight: FontWeight.w500, color: c.mutedFg),
                ),
              ),
              if (evidence.files case final files?)
                _EvidenceRow(icon: TapIcon.fileDiff, text: '工作区改动 $files 个文件', style: row),
              if (tests != null)
                _EvidenceRow(
                  icon: TapIcon.clipboardCheck,
                  text: '最近一轮：测试${testLabel[tests]}${counts != null ? ' ${counts.passed}/${counts.total}' : ''}',
                  style: row,
                  onTap: run(onResult),
                ),
              if (tasks != null)
                _EvidenceRow(icon: TapIcon.listChecks, text: 'CLI 任务 ${tasks.done}/${tasks.total} 已完成', style: row),
            ],
          ),
        ),
        // `.goal-actions`：小的按鈕，圖示 14。
        Wrap(
          spacing: 8 * px,
          runSpacing: 8 * px,
          children: [
            if (auto)
              TapButton(label: '设为我的目标', icon: TapIcon.pencil, iconSize: 14, small: true, onPressed: run(onEdit))
            else ...[
              TapButton(label: '编辑', icon: TapIcon.pencil, iconSize: 14, small: true, onPressed: run(onEdit)),
              TapButton(
                label: '放进输入框',
                icon: TapIcon.textCursorInput,
                iconSize: 14,
                small: true,
                onPressed: run(onSend),
              ),
            ],
            TapButton(label: '交付卡', icon: TapIcon.clipboardCheck, iconSize: 14, small: true, onPressed: run(onResult)),
          ],
        ),
      ],
    );
  }
}

/// 輔助證據的一行（`.goal-evidence p`、`.goal-evidence-row`）：圖示 14、字；能點的（最近一輪的測試）滑鼠移上去變品牌色。
class _EvidenceRow extends StatefulWidget {
  const _EvidenceRow({required this.icon, required this.text, required this.style, this.onTap});

  final TapIcon icon;
  final String text;
  final TextStyle style;
  final VoidCallback? onTap;

  @override
  State<_EvidenceRow> createState() => _EvidenceRowState();
}

class _EvidenceRowState extends State<_EvidenceRow> {
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final line = Row(
      spacing: 8 * cssPx(context),
      children: [
        TapIconView(widget.icon, size: 14, color: c.mutedFg),
        Flexible(
          child: Text(widget.text, style: _over ? widget.style.copyWith(color: c.brand) : widget.style),
        ),
      ],
    );
    final onTap = widget.onTap;
    if (onTap == null) return line;
    // 鍵盤（`button.goal-evidence-row`）：外框是方角。
    return FocusTap(
      onTap: onTap,
      unit: cssPx(context),
      child: Semantics(
        button: true,
        label: widget.text,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _over = true),
          onExit: (_) => setState(() => _over = false),
          child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: onTap, child: line),
        ),
      ),
    );
  }
}

/// 完成條件（`.goal-checks`）：圓形的勾選框（你勾了才算完成），一條一行。自動目標照 CLI 任務的狀態打勾（不能點），
/// 進行中的圈裡一個品牌色的點。交付卡（右側欄）也用它。
class GoalChecks extends StatelessWidget {
  const GoalChecks({super.key, required this.goal, required this.busy, required this.onCheck, this.auto = false});

  final Goal goal;
  final bool busy;
  final bool auto;
  final void Function(String id, bool done) onCheck;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: 2 * cssPx(context),
    children: [
      for (final condition in goal.conditions)
        _Check(
          condition: condition,
          auto: auto,
          onTap: auto || busy ? null : () => onCheck(condition.id, !condition.done),
        ),
    ],
  );
}

class _Check extends StatefulWidget {
  const _Check({required this.condition, required this.auto, required this.onTap});

  final GoalCondition condition;
  final bool auto;
  final VoidCallback? onTap;

  @override
  State<_Check> createState() => _CheckState();
}

class _CheckState extends State<_Check> {
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = cssPx(context);
    final condition = widget.condition;
    final doing = widget.auto && !condition.done && condition.state == 'in_progress';
    // `.goal-box`：18 見方的圓，框 1.5；勾了是實心的主要字色加白勾，進行中的框是品牌色、中間 8 的品牌色點。
    final box = Container(
      width: 18,
      height: 18,
      margin: EdgeInsets.only(top: 1 * px),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: condition.done ? c.fg : null,
        border: Border.all(
          width: 1.5,
          color: condition.done
              ? c.fg
              : doing
              ? c.brand
              : c.fg.withValues(alpha: 0.28),
        ),
      ),
      child: condition.done
          ? TapIconView(TapIcon.check, size: 12, stroke: 3, color: c.bg)
          : doing
          ? Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(color: c.brand, shape: BoxShape.circle),
            )
          : null,
    );
    final enabled = widget.onTap != null;
    final content = AnimatedContainer(
      duration: TapMotion.fast,
      padding: EdgeInsets.symmetric(horizontal: 4 * px, vertical: 5 * px),
      decoration: BoxDecoration(
        // 滑鼠移上去時淡淡的底色（`button.goal-check:hover:not(:disabled)`）。
        color: !widget.auto && enabled && _over ? c.fg.withValues(alpha: 0.05) : null,
        borderRadius: BorderRadius.circular(TapSizes.radiusSm),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 10 * px,
        children: [
          box,
          Expanded(
            child: Text(condition.text, style: TapText.sans(12.5357, height: 18.1768, color: c.fg)),
          ),
        ],
      ),
    );
    if (widget.auto) {
      return Semantics(
        label: '${conditionStateLabel(condition)}：${condition.text}',
        excludeSemantics: true,
        child: content,
      );
    }
    // 鍵盤（`button.goal-check`）：Tab 移得到、Enter／空白鍵勾選，外框跟著 --radius-sm 的圓角；正在送出時停用、移不到。
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm,
      unit: px,
      child: Semantics(
        button: true,
        toggled: condition.done,
        enabled: enabled,
        label: condition.text,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
          onEnter: (_) => setState(() => _over = true),
          onExit: (_) => setState(() => _over = false),
          child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: widget.onTap, child: content),
        ),
      ),
    );
  }
}

/// 打開設定、修改目標的面板（手機是從右推入的一頁，電腦是置中的對話框）：[goal] 是現在的目標（有才有「清除目标」），
/// [draft] 是還沒有目標時先填好的（自動目標的「设为我的目标」）。[onSave]、[onClear] 成功時傳回 true，面板收起；失敗時
/// 丟出錯誤，原因寫在面板裡。
Future<void> showGoalSheet(
  BuildContext context, {
  Goal? goal,
  Goal? draft,
  required Future<void> Function(GoalDraft draft) onSave,
  required Future<void> Function() onClear,
}) => showSheet<void>(
  context,
  title: goal != null ? '修改目标' : '设定目标',
  builder: (context) => GoalSheet(goal: goal, draft: draft, onSave: onSave, onClear: onClear),
);

/// 設定、修改目標（`GoalSheet`）：一句話與幾條完成條件（最多 12 條）；已經有目標時可以清除（先確認，0.6 秒後才按得下）。
class GoalSheet extends StatefulWidget {
  const GoalSheet({super.key, this.goal, this.draft, required this.onSave, required this.onClear});

  final Goal? goal;
  final Goal? draft;
  final Future<void> Function(GoalDraft draft) onSave;
  final Future<void> Function() onClear;

  @override
  State<GoalSheet> createState() => _GoalSheetState();
}

class _GoalSheetState extends State<GoalSheet> {
  late final TextEditingController _text;

  /// 一條一個輸入框與焦點節點；改目標時帶著原本的 id（勾過的留著勾）。
  final _conditions = <({String? id, TextEditingController text, FocusNode focus})>[];

  /// 新加的條件的 key（網頁端照 `new-${index}`；這裡每一列一個，刪了前面的也不會換成別列的輸入框）。
  final _keys = <Key>[];
  var _clearing = false;
  var _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final form = goalFormOf(widget.goal, widget.draft);
    _text = TextEditingController(text: form.text)..addListener(_changed);
    for (final condition in form.conditions) {
      _add(condition.id, condition.text);
    }
  }

  void _changed() => setState(() {});

  FocusNode _add(String? id, String text) {
    final focus = FocusNode(debugLabel: 'goal-condition');
    _conditions.add((id: id, text: TextEditingController(text: text)..addListener(_changed), focus: focus));
    _keys.add(UniqueKey());
    return focus;
  }

  void _submitCondition(int index) {
    if (index + 1 < _conditions.length) {
      _conditions[index + 1].focus.requestFocus();
      return;
    }
    if (_conditions.length < conditionLimit && _conditions[index].text.text.trim().isNotEmpty) {
      late final FocusNode next;
      setState(() => next = _add(null, ''));
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) next.requestFocus();
      });
      return;
    }
    _save();
  }

  KeyEventResult _onShortcut(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final keyboard = HardwareKeyboard.instance;
    if ((key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) &&
        (keyboard.isMetaPressed || keyboard.isControlPressed)) {
      _save();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  void dispose() {
    _text.dispose();
    for (final condition in _conditions) {
      condition.text.dispose();
      condition.focus.dispose();
    }
    super.dispose();
  }

  Future<void> _do(Future<void> Function() action) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
      if (mounted) Navigator.of(context).maybePop();
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _save() {
    final text = _text.text.trim();
    if (text.isEmpty || _busy) return;
    _do(
      () => widget.onSave((
        text: text,
        conditions: [
          for (final condition in _conditions)
            if (condition.text.text.trim().isNotEmpty) (id: condition.id, text: condition.text.text),
        ],
      )),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = cssPx(context);
    final label = TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: c.fg2);
    const placeholders = ['例如：iOS 与 Android 布局正常', '例如：错误提示清楚', '例如：登录相关测试通过'];
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: _onShortcut,
      child: SingleChildScrollView(
        // `.sheet-body` 左右 20、下面 20；`.goal-form` 上面 12、一段一段隔 16。
        padding: EdgeInsets.fromLTRB(20 * px, 12 * px, 20 * px, 20 * px),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 16 * px,
          children: [
            LabeledField(
              label: '目标',
              controller: _text,
              lines: 2,
              maxLength: goalChars,
              placeholder: '这个会话要做到什么，例如：移动端登录体验可用',
              // 觸控時不自己叫出鍵盤（蓋住下面的完成條件），點了才打字。
              autofocus: widget.goal == null && !UiScale.touchOf(context),
            ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 6 * px,
              children: [
                Text('完成条件（由你确认勾选，Tap-Code 不会自动判断是否完成）', style: label),
                Padding(
                  padding: EdgeInsets.only(top: 4 * px),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 6 * px,
                    children: [
                      for (final (index, condition) in _conditions.indexed)
                        Row(
                          key: _keys[index],
                          spacing: 8 * px,
                          children: [
                            SizedBox(
                              width: 18 * px,
                              child: Text(
                                '${index + 1}',
                                textAlign: TextAlign.right,
                                style: TapText.sans(
                                  11.1429,
                                  height: 16.7143,
                                  weight: FontWeight.w500,
                                  color: c.mutedFg,
                                ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                              ),
                            ),
                            Expanded(
                              child: _FormInput(
                                controller: condition.text,
                                focusNode: condition.focus,
                                label: '完成条件 ${index + 1}',
                                placeholder: index < placeholders.length ? placeholders[index] : '完成条件',
                                textInputAction: index + 1 < _conditions.length || _conditions.length < conditionLimit
                                    ? TextInputAction.next
                                    : TextInputAction.done,
                                onSubmitted: (_) => _submitCondition(index),
                              ),
                            ),
                            _IconButton(
                              icon: TapIcon.x,
                              label: '删除完成条件 ${index + 1}',
                              onTap: () => setState(() {
                                final removed = _conditions.removeAt(index);
                                removed.text.dispose();
                                removed.focus.dispose();
                                _keys.removeAt(index);
                              }),
                            ),
                          ],
                        ),
                    ],
                  ),
                ),
                if (_conditions.length < conditionLimit)
                  Padding(
                    padding: EdgeInsets.only(top: 6 * px),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: TapTextButton(
                        label: '添加条件',
                        icon: TapIcon.plus,
                        iconSize: 14,
                        gap: 4,
                        onPressed: () {
                          late final FocusNode next;
                          setState(() => next = _add(null, ''));
                          if (!UiScale.touchOf(context)) {
                            WidgetsBinding.instance.addPostFrameCallback((_) {
                              if (mounted) next.requestFocus();
                            });
                          }
                        },
                      ),
                    ),
                  ),
              ],
            ),
            if (_error case final error?) FormError(error),
            // `.inline-actions.is-end`：「清除目标」靠左，「取消」「保存」靠右。
            Row(
              spacing: 8 * px,
              children: [
                if (widget.goal != null)
                  _clearing
                      ? _ArmedDanger(
                          label: '确认清除目标',
                          icon: TapIcon.trash2,
                          busy: _busy,
                          onPressed: () => _do(widget.onClear),
                        )
                      : TapButton(label: '清除目标', quietDanger: true, onPressed: () => setState(() => _clearing = true)),
                const Spacer(),
                TapButton(label: '取消', onPressed: () => Navigator.of(context).maybePop()),
                TapButton(label: '保存', primary: true, onPressed: _busy || _text.text.trim().isEmpty ? null : _save),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 完成條件的輸入框（`.input-label input`）：38 高、左右留 12、圓角 8；聚焦時框混品牌色、外面一圈淡的光暈。名稱只在
/// 無障礙裡（`aria-label`）。
class _FormInput extends StatefulWidget {
  const _FormInput({
    required this.controller,
    required this.label,
    required this.placeholder,
    this.focusNode,
    this.textInputAction = TextInputAction.done,
    this.onSubmitted,
  });

  final TextEditingController controller;
  final String label;
  final String placeholder;
  final FocusNode? focusNode;
  final TextInputAction textInputAction;
  final ValueChanged<String>? onSubmitted;

  @override
  State<_FormInput> createState() => _FormInputState();
}

class _FormInputState extends State<_FormInput> {
  FocusNode? _ownFocus;

  FocusNode get _focus => widget.focusNode ?? (_ownFocus ??= FocusNode());

  void _onFocus() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    _focus.addListener(_onFocus);
  }

  @override
  void didUpdateWidget(_FormInput old) {
    super.didUpdateWidget(old);
    if (old.focusNode != widget.focusNode) {
      (old.focusNode ?? _ownFocus)?.removeListener(_onFocus);
      _focus.addListener(_onFocus);
    }
  }

  @override
  void dispose() {
    _focus.removeListener(_onFocus);
    _ownFocus?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final focused = _focus.hasFocus;
    return Semantics(
      label: widget.label,
      textField: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _focus.requestFocus,
        child: AnimatedContainer(
          duration: TapMotion.fast,
          height: 38,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          alignment: Alignment.centerLeft,
          decoration: BoxDecoration(
            color: c.bg,
            borderRadius: BorderRadius.circular(TapSizes.radiusSm),
            border: Border.all(color: focused ? c.brand.withValues(alpha: 0.45) : c.border),
            boxShadow: [if (focused) BoxShadow(color: c.brand.withValues(alpha: 0.12), spreadRadius: 3)],
          ),
          child: CupertinoTextField(
            cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
            controller: widget.controller,
            focusNode: _focus,
            decoration: null,
            padding: EdgeInsets.zero,
            style: TapText.sans(13, height: 19.5, color: c.fg),
            placeholder: widget.placeholder,
            placeholderStyle: TapText.sans(13, height: 19.5, color: c.mutedFg),
            cursorColor: c.brand,
            maxLines: 1,
            inputFormatters: [LengthLimitingTextInputFormatter(conditionChars)],
            textInputAction: widget.textInputAction,
            onSubmitted: widget.onSubmitted,
          ),
        ),
      ),
    );
  }
}

/// 只有圖示的按鈕（`.icon-button`）：`--hit` 見方、圓角 8、說明灰；按著（與滑鼠移上去）時淡灰底、圖示換主要字色。
class _IconButton extends StatefulWidget {
  const _IconButton({required this.icon, required this.label, required this.onTap});

  final TapIcon icon;
  final String label;
  final VoidCallback onTap;

  @override
  State<_IconButton> createState() => _IconButtonState();
}

class _IconButtonState extends State<_IconButton> {
  var _down = false;
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final lit = _down || (_over && !UiScale.touchOf(context));
    final hit = UiScale.touchOf(context) ? 34 * 13 / 14 : 32 * desktopPx;
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusSm,
      onPress: (down) => setState(() => _down = down),
      child: Semantics(
        button: true,
        label: widget.label,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _over = true),
          onExit: (_) => setState(() => _over = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (_) => setState(() => _down = true),
            onTapCancel: () => setState(() => _down = false),
            onTapUp: (_) => setState(() => _down = false),
            onTap: widget.onTap,
            child: AnimatedContainer(
              duration: TapMotion.fast,
              width: hit,
              height: hit,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: lit ? c.muted : null,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm),
              ),
              child: TapIconView(widget.icon, size: 15, color: lit ? c.fg : c.mutedFg),
            ),
          ),
        ),
      ),
    );
  }
}

/// 確認危險操作的那一下（`ArmedButton` 加 `.button.is-danger`）：實心紅、白字、左邊一個圖示；剛出現的 0.6 秒淡色、按
/// 不下去（`.is-arming`），之後淡入；送出中是停用的灰底。
class _ArmedDanger extends StatefulWidget {
  const _ArmedDanger({required this.label, required this.icon, required this.busy, required this.onPressed});

  final String label;
  final TapIcon icon;
  final bool busy;
  final VoidCallback onPressed;

  @override
  State<_ArmedDanger> createState() => _ArmedDangerState();
}

class _ArmedDangerState extends State<_ArmedDanger> {
  Timer? _timer;
  var _armed = false;
  var _down = false;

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
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    const white = Color(0xffffffff);
    final enabled = _armed && !widget.busy;
    // 沿用 TapButton(danger: true) 的實心危險底色（destructiveFill）；送出中是停用的灰底。
    final background = widget.busy
        ? c.muted
        : _down
        ? mix(c.destructiveFill, 0.86, c.bg)
        : c.destructiveFill;
    final foreground = widget.busy ? c.mutedFg : white;
    // 剛出現的 0.6 秒與送出中停用，Tab 移不到（網頁端 ArmedButton 的 disabled）。
    return FocusTap(
      onTap: enabled ? widget.onPressed : null,
      radius: TapSizes.radiusSm,
      onPress: (down) => setState(() => _down = down),
      child: Semantics(
        button: true,
        enabled: enabled,
        label: widget.label,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: enabled ? (_) => setState(() => _down = true) : null,
          onTapUp: (_) => setState(() => _down = false),
          onTapCancel: () => setState(() => _down = false),
          onTap: enabled ? widget.onPressed : null,
          child: AnimatedOpacity(
            duration: TapMotion.normal,
            opacity: _armed || widget.busy ? 1 : 0.4,
            // 主題的掛勾樣式（`.button.is-danger`）。
            child: PartButton(
              variants: const {'danger-fill'},
              disabled: !enabled,
              active: _down,
              box: BoxDecoration(color: background, borderRadius: BorderRadius.circular(TapSizes.radiusSm)),
              foreground: foreground,
              builder: (context, decoration, part, ink) => AnimatedContainer(
                duration: TapMotion.fast,
                height: touch ? 42 : 34 * desktopPx,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                decoration: decoration,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 7,
                  children: [
                    TapIconView(widget.icon, size: 15, color: ink),
                    Text(
                      PartText.text(part, TapType.buttonCase.apply(widget.label)),
                      style: PartText.style(
                        part,
                        TapText.sans(
                          12.5357,
                          height: 18.8036,
                          weight: TapType.button,
                          letterSpacing: noSpacing,
                          color: foreground,
                        ),
                      ),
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
}
