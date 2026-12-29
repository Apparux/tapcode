// 新会话頁的「在新的 worktree 里」：專案是 git 倉庫時才出現。打開後填名稱（預填 wt-月日-隨機）和基於的分支（預設主工作
// 目錄目前的分支）；CLI 在 `.tap-code/worktrees/<名稱>` 的 `tap/<名稱>` 分支裡工作。分支清單直接在表單裡展開（不是浮出的
// 選單：手機上也好點）。對應 web/src/WorktreeFields.tsx 與 worktree.css 的 .worktree-fields、.worktree-hint、
// .worktree-base、.worktree-pick、.worktree-branches、.worktree-branch（手機上選分支的按鈕與每一列至少 44 高）。
// 倉庫資訊由用它的頁面讀（新会话頁、新會話首頁的「更多选项」：要先知道是不是倉庫，才決定要不要畫這一塊）。
// 同時做幾個方案（[WorktreeFields.plans] 大於 1，新會話首頁才有）時一定要開：名稱後面加 -a、-b、-c，每個方案一個。
import 'package:flutter/widgets.dart';

import '../logic/plans.dart';
import '../logic/worktree.dart';
import '../theme/theme.dart';
import '../ui/controls.dart';
import '../ui/form.dart';
import '../ui/icon.dart';
import '../ui/key_focus.dart';
import '../ui/ui_scale.dart';

class WorktreeFields extends StatefulWidget {
  const WorktreeFields({
    super.key,
    required this.bases,
    required this.on,
    required this.name,
    required this.base,
    required this.onToggle,
    required this.onBase,
    required this.onSubmit,
    this.plans = 1,
    this.onSetup,
    this.setupSummary,
  });

  /// 那個專案的倉庫資訊（是倉庫才畫這一塊）。
  final WorktreeBases bases;
  final bool on;

  /// 名稱（新会话頁拿著）。
  final TextEditingController name;

  /// 基於哪個分支；空的是主工作目錄目前的分支。
  final String base;
  final ValueChanged<bool> onToggle;
  final ValueChanged<String> onBase;

  /// 在名稱欄按了 Enter（網頁端是送出整張表單）。
  final VoidCallback onSubmit;

  /// 同時做幾個方案（新會話首頁的「更多选项」）：大於 1 時開關鎖在打開，名稱要留兩個字元給後面的 -a。
  final int plans;

  /// 打開「Worktree 环境准备」配置面板（僅在後端支援 `worktreeSetup` 時傳入）。
  final VoidCallback? onSetup;

  /// 已配置的環境準備摘要（例如 `共享 1 · 复制 1`）。
  final String? setupSummary;

  @override
  State<WorktreeFields> createState() => _WorktreeFieldsState();
}

class _WorktreeFieldsState extends State<WorktreeFields> {
  /// 分支清單展開著。
  var _picking = false;

  /// 名稱欄失焦過：之後才寫名稱哪裡不對。
  var _touched = false;

  @override
  void initState() {
    super.initState();
    widget.name.addListener(_changed);
  }

  @override
  void dispose() {
    widget.name.removeListener(_changed);
    super.dispose();
  }

  void _changed() => setState(() {});

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final bases = widget.bases;
    final usable = bases.usable;
    final current = bases.branch;
    final base = widget.base.isNotEmpty ? widget.base : (current ?? '');
    final name = widget.name.text.trim();
    final locked = widget.plans > 1;
    final problem = locked ? planNameProblem(widget.name.text) : worktreeNameProblem(widget.name.text);
    final shown = name.isEmpty ? '…' : name;
    final names = locked
        ? [for (var index = 0; index < widget.plans; index++) planWorktreeName(shown, index)]
        : [shown];
    final code = TapText.mono(10.6786, height: 17.8286, color: c.fg2);
    // 幾個名稱用頓號接起來，每個都是等寬字。
    List<TextSpan> codes(List<String> items) => [
      for (final (index, item) in items.indexed) ...[
        if (index > 0) const TextSpan(text: '、'),
        TextSpan(text: item, style: code),
      ],
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 4 * k,
      children: [
        SwitchRow(
          title: '在新的 worktree 里',
          note: !usable
              ? '仓库还没有任何提交，先提交一次才能建立 worktree'
              : locked
              ? '同时做几个方案时，每个方案各在一个 worktree 里'
              : 'CLI 在自己的目录和分支里工作，不会和这个项目的其他会话互相改到；做完再合并回去',
          value: widget.on,
          dim: !usable || locked,
          onChanged: usable && !locked ? widget.onToggle : null,
        ),
        if (usable && widget.onSetup != null && !widget.on)
          _WorktreeSetupEntry(summary: widget.setupSummary, onTap: widget.onSetup!),
        if (widget.on)
          InsetGroup(
            spacing: 0,
            children: [
              Focus(
                canRequestFocus: false,
                skipTraversal: true,
                onFocusChange: (focused) {
                  if (!focused) setState(() => _touched = true);
                },
                child: LabeledField(
                  label: '名称',
                  controller: widget.name,
                  mono: true,
                  maxLength: 60,
                  onSubmitted: (_) => widget.onSubmit(),
                ),
              ),
              if (_touched && problem != null)
                Padding(
                  // margin-top −6：跟上面隔 6。
                  padding: EdgeInsets.only(top: 6 * k),
                  child: Semantics(
                    liveRegion: true,
                    child: Text(problem, style: TapText.sans(11.1429, height: 17.8286, color: c.destructive)),
                  ),
                ),
              SizedBox(height: 12 * k),
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 6 * k,
                children: [
                  ExcludeSemantics(
                    child: Text(
                      '基于分支',
                      style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: c.fg2),
                    ),
                  ),
                  _Pick(
                    base: base,
                    current: base.isNotEmpty && base == current,
                    open: _picking,
                    height: touch ? 44 : 38 * desktopPx,
                    onTap: () => setState(() => _picking = !_picking),
                  ),
                  if (_picking)
                    Semantics(
                      label: '基于分支',
                      container: true,
                      explicitChildNodes: true,
                      child: Container(
                        constraints: const BoxConstraints(maxHeight: 260 * 13 / 14),
                        padding: EdgeInsets.all(4 * k),
                        decoration: BoxDecoration(
                          color: c.bg,
                          border: Border.all(color: c.border),
                          borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                        ),
                        child: SingleChildScrollView(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              for (final branch in bases.choices)
                                _Branch(
                                  branch: branch,
                                  current: branch == current,
                                  selected: branch == base,
                                  height: touch ? 44 : 38 * desktopPx,
                                  onTap: () {
                                    widget.onBase(branch == current ? '' : branch);
                                    setState(() => _picking = false);
                                  },
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                ],
              ),
              // margin-top −4：跟上面隔 8。
              SizedBox(height: 8 * k),
              Text.rich(
                TextSpan(
                  children: [
                    TextSpan(
                      text: current != null || widget.base.isNotEmpty ? '从 $base 现在的提交开出来' : '主工作目录现在不在任何分支上，先选一个分支',
                    ),
                    const TextSpan(text: '\n分支 '),
                    ...codes([for (final item in names) worktreeBranch(item)]),
                    const TextSpan(text: '\n目录 '),
                    if (locked) ...[
                      TextSpan(text: worktreeDir(''), style: code),
                      const TextSpan(text: ' 里的 '),
                      ...codes(names),
                    ] else
                      TextSpan(text: worktreeDir(shown), style: code),
                  ],
                ),
                style: TapText.sans(11.1429, height: 17.8286, color: c.mutedFg),
                strutStyle: lineStrut(11.1429, 1.6),
              ),
              if (usable && widget.onSetup != null) ...[
                SizedBox(height: 10 * k),
                _WorktreeSetupEntry(summary: widget.setupSummary, onTap: widget.onSetup!),
              ],
            ],
          ),
      ],
    );
  }
}

class _WorktreeSetupEntry extends StatefulWidget {
  const _WorktreeSetupEntry({required this.summary, required this.onTap});

  final String? summary;
  final VoidCallback onTap;

  @override
  State<_WorktreeSetupEntry> createState() => _WorktreeSetupEntryState();
}

class _WorktreeSetupEntryState extends State<_WorktreeSetupEntry> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final summary = widget.summary;
    return Align(
      alignment: Alignment.centerLeft,
      child: FocusTap(
        onTap: widget.onTap,
        radius: TapSizes.radiusSm * k,
        unit: k,
        child: Semantics(
          container: true,
          button: true,
          label: summary == null ? 'Worktree 环境准备' : 'Worktree 环境准备，$summary',
          onTap: widget.onTap,
          excludeSemantics: true,
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            onEnter: (_) => setState(() => _hover = true),
            onExit: (_) => setState(() => _hover = false),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: widget.onTap,
              child: Container(
                constraints: BoxConstraints(minHeight: touch ? 36 : 28 * k),
                padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 4 * k),
                decoration: BoxDecoration(
                  color: _hover && !touch ? c.muted : c.bg,
                  border: Border.all(color: c.border, width: k),
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 6 * k,
                  children: [
                    TapIconView(TapIcon.slidersHorizontal, size: 13 * k, color: c.brand),
                    Text(
                      'Worktree 环境准备…',
                      style: TapText.sans(
                        11.6071,
                        height: 17.4107,
                        weight: FontWeight.w500,
                        letterSpacing: noSpacing,
                        color: c.brand,
                      ),
                    ),
                    if (summary != null && summary.isNotEmpty) ...[
                      Text('·', style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg)),
                      Text(summary, style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg)),
                    ],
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

/// 選分支的按鈕（`.worktree-pick`）：看起來像輸入框；分支名稱、「当前」、右邊的箭頭（展開時轉上去）。
class _Pick extends StatelessWidget {
  const _Pick({
    required this.base,
    required this.current,
    required this.open,
    required this.height,
    required this.onTap,
  });

  final String base;
  final bool current;
  final bool open;
  final double height;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Semantics(
      button: true,
      expanded: open,
      label: '基于分支 ${base.isEmpty ? '选择分支' : base}',
      excludeSemantics: true,
      onTap: onTap,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          constraints: BoxConstraints(minHeight: height),
          padding: EdgeInsets.symmetric(horizontal: 12 * k),
          decoration: BoxDecoration(
            color: c.bg,
            border: Border.all(color: c.border),
            borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
          ),
          child: Row(
            spacing: 8 * k,
            children: [
              TapIconView(TapIcon.gitBranch, size: 14 * k, color: c.mutedFg),
              Expanded(
                child: Row(
                  spacing: 8 * k,
                  children: [
                    Flexible(
                      child: Text(
                        base.isEmpty ? '选择分支' : base,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.mono(13, height: 19.5, color: c.fg),
                      ),
                    ),
                    if (current)
                      Container(
                        padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 1 * k),
                        decoration: BoxDecoration(
                          color: c.muted,
                          borderRadius: BorderRadius.circular(TapSizes.radiusXs * k),
                        ),
                        child: Text('当前', style: TapText.sans(10.2143, height: 15.3214, color: c.mutedFg)),
                      ),
                  ],
                ),
              ),
              AnimatedRotation(
                turns: open ? 0.5 : 0,
                duration: TapMotion.fast,
                curve: tapEase,
                child: TapIconView(TapIcon.chevronDown, size: 14 * k, color: c.mutedFg),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 分支清單的一列（`.worktree-branch`）：等寬字的名稱、目前的分支底下一行說明、選中的右邊打勾。
class _Branch extends StatefulWidget {
  const _Branch({
    required this.branch,
    required this.current,
    required this.selected,
    required this.height,
    required this.onTap,
  });

  final String branch;
  final bool current;
  final bool selected;
  final double height;
  final VoidCallback onTap;

  @override
  State<_Branch> createState() => _BranchState();
}

class _BranchState extends State<_Branch> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Semantics(
      inMutuallyExclusiveGroup: true,
      selected: widget.selected,
      checked: widget.selected,
      label: widget.branch,
      excludeSemantics: true,
      onTap: widget.onTap,
      child: MouseRegion(
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: Container(
            constraints: BoxConstraints(minHeight: widget.height),
            padding: EdgeInsets.fromLTRB(10 * k, 6 * k, 36 * k, 6 * k),
            decoration: BoxDecoration(
              color: _hover && !UiScale.touchOf(context) ? c.muted : null,
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            ),
            child: Stack(
              clipBehavior: Clip.none,
              alignment: Alignment.centerLeft,
              children: [
                Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 2 * k,
                  children: [
                    Text(
                      widget.branch,
                      style: TapText.mono(12.5357, height: 18.8036, weight: FontWeight.w500, color: c.fg),
                    ),
                    if (widget.current)
                      Text('主工作目录当前所在的分支', style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg)),
                  ],
                ),
                if (widget.selected)
                  // 右邊 11、上下置中（padding 右邊 36 的那一段裡）。
                  Positioned(
                    right: (11 - 36) * k,
                    child: TapIconView(TapIcon.check, size: 15 * k, stroke: 2.25, color: c.brand),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
