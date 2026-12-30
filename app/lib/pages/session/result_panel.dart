// 交付卡（右側欄「交付」分頁；手機是同一份面板）。對應 web/src/ResultPanel.tsx 與 review.css 的 .result-*：一輪做完後，不是
// 一段回覆，而是一張寫著證據的卡片——改了哪些檔案、跑了哪些測試（命令、退出碼、用時、統計）、有沒有提交，對照目標的完成
// 條件。測試只看 CLI 真的跑過的命令與結果；沒跑過的寫「未验证」，不顯示通過。證據的算法在 lib/logic/turn_result.dart。
// 還沒做的：「PR 与 CI」那一段（PullRequest.tsx，要伺服器上的 gh）；點測試記錄跳到對話裡那一步並展開（先切回對話、提示）。
import 'package:flutter/widgets.dart';

import '../../api/models.dart' show DevPort, Goal;
import '../../logic/format.dart' show clock;
import '../../logic/git.dart' show PullInfo;
import '../../state/workspace.dart' show ServerSpace;
import '../../logic/review.dart' show planGoal;
import '../../logic/transcript.dart';
import '../../logic/turn_result.dart';
import '../../logic/usage.dart' show formatUsd;
import '../../theme/theme.dart';
import '../../ui/context_menu.dart' show MenuEntry, overlayRect, showContextMenu;
import '../../ui/controls.dart' show Spinner, TapButton, TapTextButton, TouchHitPad, mix;
import '../../ui/drop_menu.dart' show DropMenu, LevelHead;
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/ui_scale.dart';
import '../../ui/key_focus.dart';
import 'dev_ports.dart' show devPortRows;
import 'pull_request.dart' show PullSection;
import 'goal.dart' show GoalChecks;
import 'inspector_parts.dart' show InspIconButton;

/// 交付卡上的動作（會話畫面給）。
class ResultActions {
  const ResultActions({
    this.goal,
    this.busy = false,
    this.ports = const [],
    this.onPreview,
    this.onCheck,
    this.onGoal,
    this.onRevise,
    this.onStep,
  });

  /// 你設定的目標（沒有時用 CLI 任務清單的自動目標）。
  final Goal? goal;

  /// 目標的請求送出中：條件先按不下。
  final bool busy;

  /// 這個會話開著的開發伺服器：有的話寫「打开预览」，一個就直接打開，好幾個時從按鈕冒出「预览开发服务器」那一層
  /// （網頁端 ResultPanel 的 onPreview(anchor)）。
  final List<DevPort> ports;
  final ValueChanged<int>? onPreview;
  final void Function(String condition, bool done)? onCheck;

  /// 設定或修改目標；draft 是先填好的內容（自動目標的「设为我的目标」）。
  final void Function([Goal? draft])? onGoal;

  /// 带上失败的测试继续：回到輸入卡；context 是帶上的證據（沒通過的測試、還沒確認的條件）。
  final ValueChanged<String>? onRevise;

  /// 跳到對話裡的那一步（item 是它所在的步驟組、step 是那一步）。
  final void Function(String item, String step)? onStep;
}

String _firstLine(String text) => text.split('\n').firstWhere((line) => line.trim().isNotEmpty, orElse: () => text);

class ResultPanel extends StatefulWidget {
  const ResultPanel({
    super.key,
    required this.timeline,
    required this.turn,
    required this.onTurn,
    required this.onDiff,
    required this.actions,
    this.sheet = true,
    this.pull,
    this.space,
    this.session,
    this.onReloadPull,
    this.onFillComposer,
    this.onOpenGit,
    this.onCommit,
    this.onDiffFile,
    this.onLink,
    this.readOnly = false,
  });

  final ServerSpace? space;
  final String? session;
  final VoidCallback? onReloadPull;
  final ValueChanged<String>? onFillComposer;
  final bool readOnly;

  final Timeline? timeline;

  /// 看哪一輪（提問的 key）；null 是最後做完的那一輪。
  final String? turn;
  final ValueChanged<String?> onTurn;
  final ValueChanged<String> onDiff;
  final ResultActions actions;
  final bool sheet;

  /// 這個會話所在分支的 PR 與 CI（pull_request.dart）；不是 git 倉庫、gh 用不了時是 null 或不畫。
  final PullInfo? pull;

  /// 「PR 与 CI」的「在 Git 里看」。
  final VoidCallback? onOpenGit;

  /// 點擊提交列直接跳到「Git」分頁的該筆提交詳情；未給時退回 [onOpenGit]。
  final ValueChanged<String>? onCommit;

  /// 點擊改動檔案列直接跳到該輪該檔案的 Diff；未給時退回 [onDiff]。
  final void Function(String prompt, String path)? onDiffFile;

  /// 點了 PR、CI 的連結。
  final ValueChanged<String>? onLink;

  @override
  State<ResultPanel> createState() => _ResultPanelState();
}

class _ResultPanelState extends State<ResultPanel> {
  var _showAll = false;

  @override
  void didUpdateWidget(ResultPanel old) {
    super.didUpdateWidget(old);
    if (old.turn != widget.turn) _showAll = false;
  }

  void _openTurnPicker(BuildContext anchorContext, List<Item> items, List<String> prompts, String currentPrompt) {
    final k = cssPx(anchorContext);
    final rect = overlayRect(anchorContext);
    final byKey = <String, UserItem>{
      for (final item in items)
        if (item is UserItem) item.key: item,
    };
    final entries = <MenuEntry>[];
    final start = prompts.length - 1;
    final stop = start >= 40 ? start - 39 : 0;
    for (var i = start; i >= stop; i--) {
      final key = prompts[i];
      final rank = prompts.length - i;
      final rankLabel = rank == 1 ? '最新一轮' : '倒数第 $rank 轮';
      final user = byKey[key];
      final summary = user == null ? '' : _firstLine(user.text).trim();
      final time = user?.at == null ? null : clock(user!.at!);
      entries.add(
        MenuEntry(
          id: key,
          label: rankLabel,
          note: summary.isEmpty ? null : summary,
          hint: time,
          icon: key == currentPrompt ? TapIcon.check : null,
          run: () => widget.onTurn(key),
        ),
      );
    }
    showContextMenu(
      anchorContext,
      x: rect.left,
      y: rect.bottom + 4 * k,
      flipY: rect.top - 4 * k,
      dropdown: true,
      items: entries,
    );
  }

  /// 「打开预览」：一個連接埠直接打開；好幾個時在按鈕左緣往下 4 冒出右鍵選單樣子的「预览开发服务器」那一層（放不下往上翻，
  /// 網頁端 DevPortMenu）。
  Widget _previewButton(BuildContext context, ResultActions actions) {
    final ports = actions.ports;
    final onPreview = actions.onPreview;
    Widget button(VoidCallback? onTap) =>
        TapButton(label: '打开预览', icon: TapIcon.appWindow, iconSize: 15, small: true, onPressed: onTap);
    if (onPreview == null || ports.length == 1) {
      return button(onPreview == null ? null : () => onPreview(ports.first.port));
    }
    return DropMenu(
      contextMenu: true,
      dropdown: true,
      back: '预览开发服务器',
      place: (anchor) {
        final px = cssPx(context);
        return (x: anchor.left, y: anchor.bottom + 4 * px, flipY: anchor.top - 4 * px);
      },
      builder: (context, levels) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const LevelHead(back: '', title: '预览开发服务器', onBack: null),
          devPortRows(context, levels, ports, onPreview),
        ],
      ),
      anchor: (open, toggle) => button(toggle),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final timeline = widget.timeline;
    Widget empty(String text) => Center(
      child: SingleChildScrollView(
        padding: EdgeInsets.symmetric(horizontal: 20 * k, vertical: 32 * k),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: 280 * k),
          child: Text(
            text,
            textAlign: TextAlign.center,
            style: TapText.sans(12.0714, height: 18.5, color: c.mutedFg),
          ),
        ),
      ),
    );
    if (timeline == null) return empty('读到对话记录后，这里是每一轮的交付卡。');
    final items = timeline.items;
    final actions = widget.actions;
    // 沒有設定目標時的自動目標（CLI 的任務清單）。
    final autoGoal = actions.goal == null ? planGoal(timeline) : null;
    final prompts = roundPrompts(items);
    final current = widget.turn != null && prompts.contains(widget.turn) ? widget.turn : latestFinished(items);
    final result = current == null ? null : turnResult(items, current);
    if (result == null) {
      return empty('还没有做完的一轮。CLI 做完一轮后，这里列出它改了什么、跑了哪些测试、有没有提交。');
    }
    final index = prompts.indexOf(result.prompt);
    final fromEnd = prompts.length - index;
    final status = testStatus(result.tests);
    final suites = testSuites(result.tests);
    // 被後來整套跑過蓋過的不另外算。
    final counted = [
      for (final suite in suites)
        if (suite.covered == null) suite,
    ];
    final failing = counted.where((suite) => suite.status == TestStatus.fail).length;
    // 「查看测试」先看還沒通過的那一套，都通過了看最後一次。
    final focus =
        counted.where((suite) => suite.status == TestStatus.fail).firstOrNull?.last ?? result.tests.lastOrNull;
    final goal = actions.goal ?? autoGoal;
    final files = _showAll ? result.files : result.files.take(6).toList();
    final muted = TapText.sans(11.6071, height: 11.6071 * 1.55, color: c.mutedFg);
    final head = TapText.sans(10.6786, height: 16.0179, weight: FontWeight.w500, color: c.mutedFg);
    // `.result-section`：直排、間隔 4，標題（h4）底下另外 2，標題到內容一共 6。
    Widget section(String title, List<Widget> children) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.only(bottom: 2 * k),
          child: Text(title, style: head),
        ),
        for (final child in children) ...[SizedBox(height: 4 * k), child],
      ],
    );
    final meta = [
      if (!result.finished) '进行中',
      if (result.cost != null && result.cost! > 0) formatUsd(result.cost!),
      if (result.commits.isNotEmpty) '${result.commits.length} 个提交',
    ].join(' · ');
    final card = Container(
      padding: EdgeInsets.all(16 * k),
      decoration: BoxDecoration(
        color: c.panelBg,
        border: Border.all(color: c.border, width: 1 * k),
        borderRadius: BorderRadius.circular(TapSizes.radiusLg * 1.15 * k),
      ),
      child: Semantics(
        label: '交付卡',
        explicitChildNodes: true,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 16 * k,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '任务：${_firstLine(result.text)}',
                        style: TapText.sans(13.9286, height: 19.5, weight: FontWeight.w600, color: c.fg),
                      ),
                      if (meta.isNotEmpty) ...[
                        SizedBox(height: 3 * k),
                        Text(meta, style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg)),
                      ],
                    ],
                  ),
                ),
                SizedBox(width: 12 * k),
                ExcludeSemantics(
                  child: TapIconView(TapIcon.clipboardCheck, size: 18 * k, color: c.mutedFg),
                ),
              ],
            ),
            _Stats(result: result, status: status, counted: counted, failing: failing),
            section('完成条件 · 当前目标进度', [
              if (goal != null && fromEnd > 1) Text('这里是目标现在的进度，不是那一轮当时的。', style: muted),
              if (goal != null) ...[
                Padding(
                  padding: EdgeInsets.only(bottom: 2 * k),
                  child: Row(
                    children: [
                      TapIconView(TapIcon.target, size: 14 * k, color: c.brand),
                      SizedBox(width: 6 * k),
                      Expanded(
                        child: Text(goal.text, style: TapText.sans(11.6071, height: 17.4, color: c.fg2)),
                      ),
                    ],
                  ),
                ),
                if (goal.conditions.isNotEmpty)
                  GoalChecks(
                    goal: goal,
                    busy: actions.busy,
                    auto: autoGoal != null,
                    onCheck: actions.onCheck ?? (_, _) {},
                  )
                else
                  Text('目标还没有写完成条件。', style: muted),
                // `.result-muted`：說明與按鈕放不下時換行，上下左右都隔 6。
                if (autoGoal != null)
                  Wrap(
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 6 * k,
                    runSpacing: 6 * k,
                    children: [
                      Text('自动目标：来自 CLI 的任务清单，CLI 做完一项就自动打勾。', style: muted),
                      TapTextButton(label: '设为我的目标', onPressed: () => actions.onGoal?.call(autoGoal)),
                    ],
                  ),
              ] else
                Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 6 * k,
                  runSpacing: 6 * k,
                  children: [
                    Text('还没有设定目标：写下要做到什么、哪些条件算完成，每一轮的交付卡都会对照它列出进度。', style: muted),
                    TapTextButton(label: '设定目标', onPressed: () => actions.onGoal?.call()),
                  ],
                ),
            ]),
            section('测试记录', [
              if (suites.isEmpty)
                Row(
                  children: [
                    TapIconView(TapIcon.circleDashed, size: 14 * k, color: c.mutedFg),
                    SizedBox(width: 6 * k),
                    Expanded(child: Text('这一轮没有跑测试，结果未验证。', style: muted)),
                  ],
                )
              else
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 2 * k,
                  children: [for (final suite in suites) _SuiteRow(suite: suite, onStep: actions.onStep)],
                ),
            ]),
            if (result.commits.isNotEmpty)
              section('提交', [
                for (final commit in result.commits)
                  _LinkRow(
                    label:
                        '查看提交 ${commit.hash.length > 7 ? commit.hash.substring(0, 7) : commit.hash} ${commit.subject}',
                    onTap: widget.onCommit != null ? () => widget.onCommit!(commit.hash) : widget.onOpenGit,
                    child: Row(
                      children: [
                        TapIconView(TapIcon.gitCommitHorizontal, size: 14 * k, color: c.fg2),
                        SizedBox(width: 8 * k),
                        Text(
                          commit.hash.length > 7 ? commit.hash.substring(0, 7) : commit.hash,
                          style: TapText.mono(11.6071, height: 17.4, color: c.fg),
                        ),
                        SizedBox(width: 8 * k),
                        Expanded(
                          child: Text(
                            commit.subject,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TapText.sans(11.6071, height: 17.4, color: c.fg2),
                          ),
                        ),
                      ],
                    ),
                  ),
              ]),
            if (widget.onOpenGit != null && PullSection.shown(widget.pull))
              PullSection(
                info: widget.pull,
                onOpenGit: widget.onOpenGit!,
                onLink: widget.onLink ?? (_) {},
                head: head,
                space: widget.space,
                session: widget.session,
                onReload: widget.onReloadPull,
                onFillComposer: widget.onFillComposer,
                readOnly: widget.readOnly,
              ),
            if (result.files.isNotEmpty)
              section('改动', [
                for (final file in files)
                  _LinkRow(
                    label: '查看 ${file.path} 的改动',
                    onTap: () {
                      if (widget.onDiffFile != null) {
                        widget.onDiffFile!(result.prompt, file.path);
                      } else {
                        widget.onDiff(result.prompt);
                      }
                    },
                    child: Row(
                      children: [
                        // 路徑太長時保留結尾（檔名），前面收成省略號（網頁端的 direction: rtl）。
                        Expanded(child: _TailPath(file.path)),
                        SizedBox(width: 10 * k),
                        if (file.added > 0)
                          Text('+${file.added}', style: TapText.sans(11.6071, height: 17.4, color: c.success)),
                        if (file.added > 0 && file.removed > 0) SizedBox(width: 6 * k),
                        if (file.removed > 0)
                          Text('−${file.removed}', style: TapText.sans(11.6071, height: 17.4, color: c.destructive)),
                      ],
                    ),
                  ),
                if (result.files.length > files.length)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TapTextButton(
                      label: '还有 ${result.files.length - files.length} 个文件',
                      onPressed: () => setState(() => _showAll = true),
                    ),
                  ),
              ]),
            Container(
              padding: EdgeInsets.only(top: 12 * k),
              decoration: BoxDecoration(
                border: Border(
                  top: BorderSide(color: c.border, width: 1 * k),
                ),
              ),
              child: Wrap(
                spacing: 8 * k,
                runSpacing: 8 * k,
                children: [
                  if (result.files.isNotEmpty)
                    TapButton(
                      label: '查看 Diff',
                      icon: TapIcon.fileDiff,
                      iconSize: 15,
                      small: true,
                      onPressed: () => widget.onDiff(result.prompt),
                    ),
                  if (actions.ports.isNotEmpty) _previewButton(context, actions),
                  if (focus != null)
                    TapButton(
                      label: '查看测试',
                      icon: TapIcon.listChecks,
                      iconSize: 15,
                      small: true,
                      onPressed: () => actions.onStep?.call(focus.item, focus.key),
                    ),
                  // 測試沒過：把失敗的命令、退出碼與那幾行（還有沒勾的完成條件）放進輸入卡，你看過再送。
                  if (result.finished && failing > 0)
                    TapButton(
                      label: '带上失败的测试继续',
                      icon: TapIcon.wrench,
                      iconSize: 15,
                      small: true,
                      onPressed: actions.onRevise == null
                          ? null
                          : () => actions.onRevise!(
                              reviseDraft(result, [
                                for (final item in actions.goal?.conditions ?? const [])
                                  if (!item.done) item.text,
                              ]),
                            ),
                    ),
                ],
              ),
            ),
            Text(
              result.finished ? '测试结果来自 CLI 实际执行的命令与退出码；没有跑测试的写“未验证”。' : '这一轮还在进行，做完后这里会列出它改了什么、跑了哪些测试。',
              style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg),
            ),
          ],
        ),
      ),
    );
    final bottom = widget.sheet ? MediaQuery.viewPaddingOf(context).bottom : 0.0;
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(12 * k, 12 * k, 12 * k, bottom > 12 ? bottom : 12 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10 * k,
        children: [
          Semantics(
            label: '切换轮次',
            explicitChildNodes: true,
            child: Row(
              children: [
                TouchHitPad(
                  minWidth: 36,
                  minHeight: 36,
                  child: InspIconButton(
                    icon: TapIcon.chevronLeft,
                    label: '上一轮',
                    size: 16,
                    onTap: index <= 0 ? null : () => widget.onTurn(prompts[index - 1]),
                  ),
                ),
                Expanded(
                  child: Center(
                    child: prompts.length > 1
                        ? Builder(
                            builder: (anchorContext) {
                              final label =
                                  '${fromEnd == 1 ? '最新一轮' : '倒数第 $fromEnd 轮'}${result.at != null ? ' · ${clock(result.at!)}' : ''}';
                              void open() => _openTurnPicker(anchorContext, items, prompts, result.prompt);
                              return TouchHitPad(
                                minHeight: 36,
                                child: FocusTap(
                                  onTap: open,
                                  radius: TapSizes.radiusSm * k,
                                  unit: k,
                                  child: Semantics(
                                    container: true,
                                    button: true,
                                    label: '选择轮次，当前为$label',
                                    onTap: open,
                                    excludeSemantics: true,
                                    child: GestureDetector(
                                      behavior: HitTestBehavior.opaque,
                                      onTap: open,
                                      child: Padding(
                                        padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 4 * k),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Flexible(
                                              child: Text(
                                                label,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg),
                                              ),
                                            ),
                                            SizedBox(width: 4 * k),
                                            TapIconView(TapIcon.chevronDown, size: 13 * k, color: c.mutedFg),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              );
                            },
                          )
                        : Text(
                            '${fromEnd == 1 ? '最新一轮' : '倒数第 $fromEnd 轮'}${result.at != null ? ' · ${clock(result.at!)}' : ''}',
                            textAlign: TextAlign.center,
                            style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg),
                          ),
                  ),
                ),
                TouchHitPad(
                  minWidth: 36,
                  minHeight: 36,
                  child: InspIconButton(
                    icon: TapIcon.chevronRight,
                    label: '下一轮',
                    size: 16,
                    onTap: index < 0 || index >= prompts.length - 1 ? null : () => widget.onTurn(prompts[index + 1]),
                  ),
                ),
              ],
            ),
          ),
          card,
        ],
      ),
    );
  }
}

/// 三格（`.result-stats`）：改动文件、测试、用时（數字大一點，狀態上色；沒跑測試是灰的「未验证」）。
class _Stats extends StatelessWidget {
  const _Stats({required this.result, required this.status, required this.counted, required this.failing});

  final TurnResult result;
  final TestStatus status;
  final List<TestSuite> counted;
  final int failing;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final label = TapText.sans(11.1429, height: 16.7143, color: c.mutedFg);
    final number = TapText.sans(17.6429, height: 20.2893, weight: FontWeight.w600, color: c.fg);
    final small = TapText.sans(11.1429, height: 16.7143, color: c.mutedFg);
    Widget cell(String title, Widget value, [String? note]) => Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: label),
          SizedBox(height: 4 * k),
          value,
          if (note != null) ...[SizedBox(height: 2 * k), Text(note, style: small)],
        ],
      ),
    );
    final first = counted.firstOrNull?.last.counts;
    final note = counted.length > 1
        ? (failing > 0 ? '$failing/${counted.length} 套未通过' : '${counted.length} 套')
        : first == null
        ? null
        : '${first.passed} / ${first.total}';
    return Container(
      padding: EdgeInsets.fromLTRB(12 * k, 12 * k, 12 * k, 10 * k),
      decoration: BoxDecoration(
        color: mix(c.fg, 0.035, const Color(0x00000000)),
        borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8 * k,
        children: [
          cell('改动文件', Text('${result.files.length}', style: number)),
          cell(
            '测试',
            Text(
              testLabel[status]!,
              style: TapText.sans(
                13.9286,
                height: 20.8929,
                weight: FontWeight.w600,
                color: switch (status) {
                  TestStatus.pass => c.success,
                  TestStatus.fail => c.destructive,
                  _ => c.mutedFg,
                },
              ),
            ),
            note,
          ),
          cell(
            '用时',
            Text(
              result.ms != null
                  ? duration(result.ms!)
                  : result.finished
                  ? '—'
                  : '进行中',
              style: number,
            ),
          ),
        ],
      ),
    );
  }
}

/// 一套測試（`.result-run`）：狀態圖示、命令（等寬、放不下時省略）、退出碼與用時；跑了好幾次時下面每一次一顆小鈕。點了跳到
/// 對話裡那一次的輸出。
class _SuiteRow extends StatefulWidget {
  const _SuiteRow({required this.suite, required this.onStep});

  final TestSuite suite;
  final void Function(String item, String step)? onStep;

  @override
  State<_SuiteRow> createState() => _SuiteRowState();
}

class _SuiteRowState extends State<_SuiteRow> {
  var _over = false;

  Widget _icon(TestRun run, double size) {
    final c = TapTheme.colorsOf(context);
    if (run.ok == null) return Spinner(size: size, color: c.mutedFg);
    return TapIconView(
      run.ok! ? TapIcon.circleCheck : TapIcon.circleX,
      size: size,
      stroke: 2,
      color: run.ok! ? c.success : c.destructive,
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final suite = widget.suite;
    final run = suite.last;
    final earlier = suite.runs.sublist(0, suite.runs.length - 1);
    final failedBefore = earlier.where((item) => item.ok == false).length;
    final meta = [
      if (run.code != null) '退出码 ${run.code}' else if (run.ok == false) '失败',
      if (run.ms != null) duration(run.ms!),
      if (run.counts != null) '${run.counts!.passed}/${run.counts!.total}',
      if (earlier.isNotEmpty)
        failedBefore > 0 ? '跑了 ${suite.runs.length} 次，前面失败 $failedBefore 次' : '跑了 ${suite.runs.length} 次',
      if (suite.covered != null) '后面整套跑过（${suite.covered}）',
    ].join(' · ');
    final touch = UiScale.touchOf(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        FocusTap(
          onTap: widget.onStep == null ? null : () => widget.onStep!(run.item, run.key),
          radius: TapSizes.radiusSm * k,
          unit: k,
          child: Semantics(
            container: true,
            button: true,
            label: '${run.command}${meta.isEmpty ? '' : '，$meta'}',
            onTap: () => widget.onStep?.call(run.item, run.key),
            excludeSemantics: true,
            child: MouseRegion(
              onEnter: (_) => setState(() => _over = true),
              onExit: (_) => setState(() => _over = false),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => widget.onStep?.call(run.item, run.key),
                child: Container(
                  padding: EdgeInsets.all(6 * k),
                  decoration: BoxDecoration(
                    color: _over && !touch ? mix(c.fg, 0.05, const Color(0x00000000)) : null,
                    borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                  ),
                  child: Row(
                    children: [
                      _icon(run, 15 * k),
                      SizedBox(width: 8 * k),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              run.command,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TapText.mono(11.6071, height: 17.4107, color: c.fg),
                            ),
                            if (meta.isNotEmpty)
                              Text(meta, style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg)),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
        // 跑了好幾次：每一次都可以點過去看那一次的輸出（例如前面失敗的那次）。
        if (suite.runs.length > 1)
          Padding(
            padding: EdgeInsets.fromLTRB(29 * k, 2 * k, 6 * k, 4 * k),
            child: Wrap(
              spacing: (touch ? 6 : 4) * k,
              runSpacing: (touch ? 6 : 4) * k,
              children: [
                for (final (order, item) in suite.runs.indexed)
                  TouchHitPad(
                    minWidth: 32,
                    minHeight: 32,
                    child: FocusTap(
                      onTap: widget.onStep == null ? null : () => widget.onStep!(item.item, item.key),
                      radius: TapSizes.radiusPill,
                      unit: k,
                      child: Semantics(
                        container: true,
                        button: true,
                        label: '第 ${order + 1} 次${item.code != null ? '，退出码 ${item.code}' : ''}',
                        onTap: () => widget.onStep?.call(item.item, item.key),
                        excludeSemantics: true,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () => widget.onStep?.call(item.item, item.key),
                          child: Container(
                            height: touch ? 32 : 24 * 13 / 14,
                            padding: EdgeInsets.symmetric(horizontal: (touch ? 10 : 8) * k),
                            decoration: BoxDecoration(
                              border: Border.all(color: c.border, width: 1 * k),
                              borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                _icon(item, 12 * k),
                                SizedBox(width: 4 * k),
                                Text('第 ${order + 1} 次', style: TapText.sans(10.6786, height: 16, color: c.fg2)),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

/// 交付卡內可點擊跳轉的提交／檔案列：懸停淡灰底、右側細箭頭提示可直達。
class _LinkRow extends StatefulWidget {
  const _LinkRow({required this.label, required this.child, this.onTap});

  final String label;
  final Widget child;
  final VoidCallback? onTap;

  @override
  State<_LinkRow> createState() => _LinkRowState();
}

class _LinkRowState extends State<_LinkRow> {
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final onTap = widget.onTap;
    if (onTap == null) return widget.child;
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    return TouchHitPad(
      minHeight: 32,
      child: FocusTap(
        onTap: onTap,
        radius: TapSizes.radiusXs * 6 / 5 * k,
        unit: k,
        child: Semantics(
          container: true,
          button: true,
          label: widget.label,
          onTap: onTap,
          excludeSemantics: true,
          child: MouseRegion(
            onEnter: (_) => setState(() => _over = true),
            onExit: (_) => setState(() => _over = false),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onTap,
              child: Container(
                padding: EdgeInsets.symmetric(horizontal: 4 * k, vertical: 3 * k),
                decoration: BoxDecoration(
                  color: _over && !touch ? mix(c.fg, 0.05, const Color(0x00000000)) : null,
                  borderRadius: BorderRadius.circular(TapSizes.radiusXs * 6 / 5 * k),
                ),
                child: Row(
                  children: [
                    Expanded(child: widget.child),
                    SizedBox(width: 6 * k),
                    TapIconView(TapIcon.chevronRight, size: 12 * k, color: c.mutedFg),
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

/// 路徑太長時保留結尾（檔名），前面收成「…」（網頁端 `.result-files .mono` 的 direction: rtl 與省略號）。
class _TailPath extends StatelessWidget {
  const _TailPath(this.path);

  final String path;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final style = TapText.mono(11.6071, height: 17.4107, color: c.fg2);
    return LayoutBuilder(
      builder: (context, box) {
        final painter = TextPainter(
          text: TextSpan(text: path, style: style),
          textDirection: TextDirection.ltr,
          maxLines: 1,
        )..layout();
        var text = path;
        if (painter.width > box.maxWidth) {
          // 從前面一個字一個字拿掉，直到「…」加上剩下的放得下。
          var start = 0;
          while (start < path.length) {
            start++;
            painter.text = TextSpan(text: '…${path.substring(start)}', style: style);
            painter.layout();
            if (painter.width <= box.maxWidth) break;
          }
          text = '…${path.substring(start)}';
        }
        painter.dispose();
        return Text(text, maxLines: 1, softWrap: false, overflow: TextOverflow.clip, style: style);
      },
    );
  }
}
