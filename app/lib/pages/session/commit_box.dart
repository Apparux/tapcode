// 「改动」的 git 範圍是提交工具（對應 IntelliJ 的 Commit 工具視窗）。對應 web/src/CommitBox.tsx（勾選要提交的檔案、提交區、
// 合併或變基停在一半時的橫幅、檔案的「⋯」）、GitUi.tsx 的 GitErrorView、WorkingNote、ConfirmView，與 git.css 的
// .commit-area、.commit-message、.commit-row、.git-check、.git-banner、.git-error、.git-working、.git-confirm。
// 跟網頁端不同：推送被拒絕之後的「拉取」「推送并设置上游」「强制推送…」直接在錯誤說明下面做（網頁端是推送鈕上方的選單），
// 拉取要選合併或變基時在同一處換成兩顆按鈕。
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../api/models.dart' show Json;
import '../../cli/index.dart' show cliOf;
import '../../logic/git.dart';
import '../../logic/git_errors.dart';
import '../../state/git_runner.dart';
import '../../state/workspace.dart' show ServerSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart' show TapButton, TapTextButton, TouchHitPad, mix;
import '../../ui/cursor_blink.dart';
import '../../ui/drop_menu.dart';
import '../../ui/form.dart' show cssPx, hitOf;
import '../../ui/git_notice.dart';
import '../../ui/icon.dart';
import '../../ui/option_menu.dart' show DangerButton;
import '../../ui/ui_scale.dart';
import 'git_menus.dart' show GitMenuItem;
import 'inspector_parts.dart';
import '../../ui/key_focus.dart';
import '../../ui/menu_focus.dart' show FocusRing;

/// 沒勾的檔案（依會話記在記憶體裡）：新出現的檔案預設勾上。
final _excluded = <String, Set<String>>{};

/// 還沒送出的提交說明。
final _drafts = <String, String>{};

/// 已消費過的 compose 聚焦請求（依會話記住，避免重返分頁時重複搶焦點）。
final _consumedCompose = <String, int>{};

/// 持久化推送／拉取失敗的錯誤狀態（含操作類型，供外層跨元件生命週期保留恢復條）。
typedef GitFailure = ({Object error, GitDoing doing});

/// 衝突檔案排在最上面，其他照 git 的順序。
List<GitFile> conflictsFirst(List<GitFile> files) {
  final conflicted = files.where((file) => file.kind == 'conflicted').toList();
  return conflicted.isEmpty ? files : [...conflicted, ...files.where((file) => file.kind != 'conflicted')];
}

/// 勾了哪些檔案要提交（網頁端的 useCommitSelection）。衝突中的檔案不能提交，不算在內。
class CommitSelection {
  CommitSelection(this.session, List<GitFile> files)
    : _candidates = [
        for (final file in files)
          if (file.kind != 'conflicted') file.path,
      ];

  final String session;
  final List<String> _candidates;

  Set<String> get _off => _excluded[session] ?? const {};

  List<String> get included => [
    for (final path in _candidates)
      if (!_off.contains(path)) path,
  ];

  /// true 全部、null 一部分、false 沒有。
  bool? get state {
    final count = included.length;
    if (_candidates.isNotEmpty && count == _candidates.length) return true;
    return count > 0 ? null : false;
  }

  bool isIncluded(String path) => !_off.contains(path);

  void toggle(String path) {
    final next = {..._off};
    if (!next.remove(path)) next.add(path);
    _excluded[session] = next;
  }

  void setAll(bool value) => _excluded[session] = value ? {} : {..._candidates};
}

/// CLI 正在工作時做寫入：提醒一行，但不擋（`.git-working`）。
class WorkingNote extends StatelessWidget {
  const WorkingNote({super.key, required this.agent});

  final String agent;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final name = cliOf(agent)?.short ?? 'CLI';
    return Row(
      children: [
        TapIconView(TapIcon.info, size: 13 * k, color: c.mutedFg),
        SizedBox(width: 6 * k),
        Expanded(
          child: Text('$name 正在工作，git 操作可能和它冲突', style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg)),
        ),
      ],
    );
  }
}

/// 原地的確認（`.git-confirm`）：一段說明、「取消」與動作鍵；危險的動作是實心紅，出現後 0.6 秒內按不下去。
class ConfirmView extends StatelessWidget {
  const ConfirmView({
    super.key,
    required this.text,
    required this.action,
    required this.onCancel,
    required this.onConfirm,
    this.title,
    this.danger = false,
    this.busy = false,
    this.padding,
  });

  final String? title;
  final String text;
  final String action;
  final bool danger;
  final bool busy;
  final VoidCallback onCancel;
  final VoidCallback onConfirm;
  final EdgeInsets? padding;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Semantics(
      explicitChildNodes: true,
      child: Padding(
        padding: padding ?? EdgeInsets.all(10 * k),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (title != null) ...[
              Text(
                title!,
                style: TapText.sans(
                  12.5357,
                  height: 18.8,
                  weight: FontWeight.w600,
                  color: danger ? c.destructive : c.fg,
                ),
              ),
              SizedBox(height: 6 * k),
            ],
            Text(
              text,
              style: TapText.sans(12.0714, height: 12.0714 * 1.6, color: c.fg2),
            ),
            SizedBox(height: 14 * k),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TapButton(label: '取消', small: true, onPressed: onCancel),
                SizedBox(width: 8 * k),
                if (danger)
                  DangerButton(
                    label: action,
                    armKey: text,
                    onPressed: () {
                      if (!busy) onConfirm();
                    },
                  )
                else
                  TapButton(label: action, small: true, primary: true, busy: busy, onPressed: busy ? null : onConfirm),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 出錯時（`.git-error`）：發生了什麼、該怎麼辦、能直接按的下一步，git 的原文摺在「详细信息」裡。危險的下一步（強制推送、
/// 強制刪除、仍然標記為已解決）不做成按鈕，是下面一行小字的連結。
class GitErrorView extends StatefulWidget {
  const GitErrorView({super.key, required this.error, required this.doing, this.busy = false, this.onStep});

  final Object error;
  final GitDoing doing;
  final bool busy;
  final ValueChanged<NextStep>? onStep;

  @override
  State<GitErrorView> createState() => _GitErrorViewState();
}

class _GitErrorViewState extends State<GitErrorView> {
  var _detail = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final error = widget.error;
    final git = error is GitError ? error : GitError(error.toString().isEmpty ? '操作失败' : '$error', GitErrorKind.other);
    final advice = adviceFor(git.kind, git.message, widget.doing);
    final steps = [
      for (final step in advice.steps)
        if (!riskySteps.contains(step)) step,
    ];
    final risky = [
      for (final step in advice.steps)
        if (riskySteps.contains(step)) step,
    ];
    final text = TapText.sans(11.6071, height: 11.6071 * 1.6, color: c.fg2);
    final onStep = widget.onStep;
    return Semantics(
      liveRegion: true,
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 10 * k),
        decoration: BoxDecoration(
          color: mix(c.destructive, 0.07, const Color(0x00000000)),
          borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              advice.title,
              style: TapText.sans(12.0714, height: 12.0714 * 1.6, weight: FontWeight.w600, color: c.destructive),
            ),
            if (advice.title != git.message) ...[SizedBox(height: 4 * k), Text(git.message, style: text)],
            if (advice.hint != null) ...[SizedBox(height: 4 * k), Text(advice.hint!, style: text)],
            if (onStep != null && steps.isNotEmpty) ...[
              SizedBox(height: 10 * k),
              Wrap(
                spacing: 8 * k,
                runSpacing: 8 * k,
                children: [
                  for (final step in steps)
                    TapButton(label: stepLabel[step]!, small: true, onPressed: widget.busy ? null : () => onStep(step)),
                ],
              ),
            ],
            if (onStep != null && risky.isNotEmpty) ...[
              SizedBox(height: 4 * k),
              Wrap(
                spacing: 16 * k,
                children: [
                  for (final step in risky)
                    _RiskyLink(label: stepLabel[step]!, onTap: widget.busy ? null : () => onStep(step)),
                ],
              ),
            ],
            if (git.detail.isNotEmpty) ...[
              SizedBox(height: 6 * k),
              FocusTap(
                onTap: () => setState(() => _detail = !_detail),
                unit: k,
                child: Semantics(
                  button: true,
                  expanded: _detail,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => setState(() => _detail = !_detail),
                    child: Text('详细信息', style: TapText.sans(11.1429, height: 16.7, color: c.mutedFg)),
                  ),
                ),
              ),
              if (_detail)
                Container(
                  constraints: const BoxConstraints(maxHeight: 160),
                  margin: EdgeInsets.only(top: 6 * k),
                  child: SingleChildScrollView(
                    child: Text(git.detail, style: TapText.mono(10.2143, height: 15.3, color: c.mutedFg)),
                  ),
                ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 危險的下一步（`.git-error-link`）：灰色小字、底線；觸控時點得到的高度 36。
class _RiskyLink extends StatelessWidget {
  const _RiskyLink({required this.label, required this.onTap});

  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    return FocusTap(
      onTap: onTap,
      unit: cssPx(context),
      child: Semantics(
        container: true,
        button: true,
        enabled: onTap != null,
        label: label,
        onTap: onTap,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Opacity(
            opacity: onTap == null ? 0.45 : 1,
            child: SizedBox(
              height: touch ? 36 : 26 * desktopPx,
              child: Center(
                widthFactor: 1,
                child: Text(
                  label,
                  style: TapText.sans(11.1429, height: 16.7, color: c.mutedFg).copyWith(
                    decoration: TextDecoration.underline,
                    decorationColor: mix(c.mutedFg, 0.45, const Color(0x00000000)),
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

/// 「修改上一次提交」這類勾選（`.git-check`）：16 見方的框、旁邊一行字。
class GitCheck extends StatelessWidget {
  const GitCheck({super.key, required this.value, required this.label, required this.onChanged, this.size = 11.1429});

  final bool value;
  final String label;

  /// 是 null 時按不下（淡到 0.45）。
  final ValueChanged<bool>? onChanged;
  final double size;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final enabled = onChanged != null;
    // 鍵盤：焦點在核取框上（`.git-check input[type=checkbox]`），Tab 移得到、空白鍵切換，外框只畫在核取框上（圓角 4）。
    return FocusTap.builder(
      onTap: enabled ? () => onChanged!(!value) : null,
      builder: (context, focused) => Semantics(
        container: true,
        checked: value,
        enabled: enabled,
        label: label,
        onTap: enabled ? () => onChanged!(!value) : null,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: enabled ? () => onChanged!(!value) : null,
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: hitOf(context)),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                FocusRing(
                  on: focused,
                  radius: 4 * k,
                  unit: k,
                  child: Opacity(
                    opacity: enabled ? 1 : 0.45,
                    child: SizedBox(
                      width: 16 * k,
                      height: 16 * k,
                      child: FittedBox(child: CheckMark(state: value)),
                    ),
                  ),
                ),
                SizedBox(width: 8 * k),
                Text(
                  label,
                  style: TapText.sans(size, height: size * 1.5, color: c.fg2),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 底部的提交區：說明、修改上一次提交、提交與提交并推送（按鈕上寫勾了幾個）。
class CommitArea extends StatefulWidget {
  const CommitArea({
    super.key,
    required this.space,
    required this.session,
    required this.status,
    required this.runner,
    required this.working,
    required this.agent,
    required this.included,
    required this.compose,
    required this.sheet,
    this.onResolve,
    this.onPushWarning,
  });

  final ServerSpace space;
  final String session;
  final GitStatus status;
  final GitRunner runner;
  final bool working;
  final String agent;
  final List<String> included;

  /// 「提交代码…」打開時換一個值：把焦點放進提交說明。
  final int compose;

  /// 手機的面板（底下讓出 Home 指示條）。
  final bool sheet;

  /// 「去解决冲突」：回到改動清單。
  final VoidCallback? onResolve;

  /// 提交成功但推送被拒時交由外層（如 ChangesPanel）持久顯示恢復條，避免工作區變乾淨卸載 CommitArea 後錯誤蒸發。
  final ValueChanged<Object>? onPushWarning;

  @override
  State<CommitArea> createState() => _CommitAreaState();
}

/// 失敗之後要接著做的：拉取要選合併或變基、強制推送要先確認。
enum _Pending { none, pullChoice, forcePush }

class _CommitAreaState extends State<CommitArea> {
  late final _message = TextEditingController(text: _drafts[widget.session] ?? '');
  final _focus = FocusNode(debugLabel: 'commit-message');
  var _amend = false;
  var _saved = '';
  ({Object error, GitDoing doing})? _failure;
  var _pending = _Pending.none;
  Json? _choice;

  @override
  void initState() {
    super.initState();
    widget.runner.addListener(_changed);
    _message.addListener(_changed);
    _focusCompose();
  }

  @override
  void didUpdateWidget(CommitArea old) {
    super.didUpdateWidget(old);
    if (old.runner != widget.runner) {
      old.runner.removeListener(_changed);
      widget.runner.addListener(_changed);
    }
    if (old.compose != widget.compose) _focusCompose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  /// 「提交代码…」帶來的：把焦點放進說明（同時相容遞增計數與毫秒時間戳，每次請求只消費一次）。
  void _focusCompose() {
    final compose = widget.compose;
    if (compose <= 0) return;
    if (_consumedCompose[widget.session] == compose) return;
    if (compose > 1000000000000 && DateTime.now().millisecondsSinceEpoch - compose > 3000) return;
    _consumedCompose[widget.session] = compose;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
  }

  @override
  void dispose() {
    widget.runner.removeListener(_changed);
    _message.dispose();
    _focus.dispose();
    super.dispose();
  }

  /// 打開「修改上一次提交」時帶入上一次的說明，關掉時換回原本寫到一半的。
  Future<void> _toggleAmend(bool next) async {
    if (next) {
      _saved = _message.text;
      setState(() => _amend = true);
      final head = widget.status.head;
      if (head == null) return;
      try {
        final detail = await gitGet<Map<String, dynamic>>(widget.space, '${gitBase(widget.session)}/commits/$head');
        if (!mounted || !_amend) return;
        final subject = detail['subject'] as String? ?? '';
        final body = detail['body'] as String? ?? '';
        _message.text = body.isNotEmpty ? '$subject\n\n$body' : subject;
      } catch (_) {
        // 讀不到上一次的說明：照樣可以寫新的。
      }
    } else {
      _message.text = _saved;
      setState(() => _amend = false);
    }
  }

  bool get _ready =>
      _message.text.trim().isNotEmpty && (widget.included.isNotEmpty || _amend) && widget.runner.busy == null;

  Future<void> _commit(bool push) async {
    if (!_ready) return;
    setState(() {
      _failure = null;
      _pending = _Pending.none;
    });
    try {
      final done = await widget.runner.run('commit', {
        'message': _message.text,
        'paths': widget.included,
        'amend': _amend,
        'push': push,
      }, push ? 'commit-push' : 'commit');
      if (!mounted) return;
      showGitNotice(context, done.message);
      _drafts.remove(widget.session);
      _saved = '';
      _message.clear();
      setState(() {
        _amend = false;
        if (done.warningError case final warning?) {
          if (widget.onPushWarning case final lift?) {
            lift(warning);
          } else {
            _failure = (error: warning, doing: GitDoing.push);
          }
        }
      });
    } catch (error) {
      if (mounted) setState(() => _failure = (error: error, doing: GitDoing.commit));
    }
  }

  /// 失敗之後的下一步。
  Future<void> _step(NextStep next) async {
    final failure = _failure;
    switch (next) {
      case NextStep.pull:
        await _run('pull', {}, GitDoing.pull);
      case NextStep.forcePush:
        setState(() => _pending = _Pending.forcePush);
      case NextStep.push:
        await _run('push', {'force': false}, GitDoing.push);
      case NextStep.retry when failure?.doing == GitDoing.push:
        await _run('push', {'force': false}, GitDoing.push);
      case NextStep.retry:
        await _commit(false);
      case NextStep.fetch:
        await _run('fetch', {}, GitDoing.fetch);
      case NextStep.resolve || NextStep.commit:
        widget.onResolve?.call();
      default:
        break;
    }
  }

  /// 送一個 git 操作：成功了提示並收起失敗的說明；拉取要選合併或變基時換成兩顆按鈕。
  Future<void> _run(String action, Map<String, Object?> body, GitDoing doing) async {
    try {
      final done = await widget.runner.run(action, body, action);
      if (!mounted) return;
      if (done.choice != null) {
        setState(() {
          _choice = done.choice;
          _pending = _Pending.pullChoice;
        });
        return;
      }
      showGitNotice(context, done.message);
      setState(() {
        _failure = null;
        _pending = _Pending.none;
      });
    } catch (error) {
      if (mounted) {
        setState(() {
          _failure = (error: error, doing: doing);
          _pending = _Pending.none;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final count = widget.included.length;
    final busy = widget.runner.busy;
    final ready = _ready;
    final suffix = count > 0 ? '（$count）' : '';
    final bottom = widget.sheet ? MediaQuery.viewPaddingOf(context).bottom : 0.0;
    final keyboard = MediaQuery.viewInsetsOf(context).bottom > 0;
    return Container(
      padding: EdgeInsets.fromLTRB(10 * k, 8 * k, 10 * k, keyboard || bottom < 10 ? 10 * k : bottom),
      decoration: BoxDecoration(
        color: c.bg,
        border: Border(
          top: BorderSide(color: c.border, width: 1 * k),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (widget.working) ...[WorkingNote(agent: widget.agent), SizedBox(height: 6 * k)],
          if (_failure case final failure?) ...[
            Padding(
              padding: EdgeInsets.only(top: 2 * k),
              child: GitErrorView(error: failure.error, doing: failure.doing, busy: busy != null, onStep: _step),
            ),
            SizedBox(height: 6 * k),
          ],
          if (_pending == _Pending.forcePush) ...[
            ConfirmView(
              text: '将以本地的分支覆盖远程的同名分支。--force-with-lease 仅在远程没有尚未获取的提交时覆盖，否则拒绝推送。',
              action: '强制推送',
              danger: true,
              busy: busy != null,
              padding: EdgeInsets.zero,
              onCancel: () => setState(() => _pending = _Pending.none),
              onConfirm: () => _run('push', {'force': true}, GitDoing.forcePush),
            ),
            SizedBox(height: 6 * k),
          ],
          if (_pending == _Pending.pullChoice && _choice != null) ...[
            _PullChoice(
              choice: _choice!,
              busy: busy != null,
              onMode: (mode) => _run('pull', {'mode': mode}, GitDoing.pull),
              onCancel: () => setState(() => _pending = _Pending.none),
            ),
            SizedBox(height: 6 * k),
          ],
          _MessageField(
            controller: _message,
            focusNode: _focus,
            placeholder: _amend ? '修改上一次提交的说明' : '提交说明',
            onChanged: (text) {
              if (!_amend) _drafts[widget.session] = text;
            },
            onSubmit: () => _commit(false),
          ),
          SizedBox(height: 6 * k),
          _CommitRow(
            spacing: 8 * k,
            runSpacing: 4 * k,
            children: [
              GitCheck(
                value: _amend,
                label: '修改上一次提交',
                onChanged: widget.status.head == null || busy != null ? null : _toggleAmend,
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TapButton(
                    label: '提交并推送$suffix',
                    small: true,
                    spin: busy == 'commit-push',
                    onPressed: ready && widget.status.branch != null ? () => _commit(true) : null,
                  ),
                  SizedBox(width: 6 * k),
                  TapButton(
                    label: '${_amend ? '修改提交' : '提交'}$suffix',
                    small: true,
                    primary: true,
                    spin: busy == 'commit',
                    onPressed: ready ? () => _commit(false) : null,
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 「修改上一次提交」與兩顆提交鈕那一列（`.commit-row`：`justify-content: space-between`、`flex-wrap: wrap`、間距 4 8）：
/// 放得下時勾選靠左、按鈕靠右，上下置中；放不下時按鈕換到下一行，照舊靠右（`.commit-buttons` 的 `margin-left: auto`）。
/// Wrap 的 spaceBetween 遇到一行只有一個時靠左（電腦的右側欄窄，按鈕跑到左邊），所以自己排。第一個是勾選，第二個是按鈕。
class _CommitRow extends MultiChildRenderObjectWidget {
  const _CommitRow({required this.spacing, required this.runSpacing, required super.children})
    : assert(children.length == 2);

  final double spacing;
  final double runSpacing;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderCommitRow(spacing, runSpacing);

  @override
  void updateRenderObject(BuildContext context, _RenderCommitRow renderObject) => renderObject
    ..spacing = spacing
    ..runSpacing = runSpacing;
}

class _CommitRowData extends ContainerBoxParentData<RenderBox> {}

class _RenderCommitRow extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _CommitRowData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _CommitRowData> {
  _RenderCommitRow(this._spacing, this._runSpacing);

  double _spacing;
  set spacing(double value) {
    if (value == _spacing) return;
    _spacing = value;
    markNeedsLayout();
  }

  double _runSpacing;
  set runSpacing(double value) {
    if (value == _runSpacing) return;
    _runSpacing = value;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _CommitRowData) child.parentData = _CommitRowData();
  }

  /// 排好之後的大小與兩個的位置；[measure] 量一個的大小（排版時順便排它，算乾排版時不排）。
  ({Size size, Offset lead, Offset tail}) _arrange(
    BoxConstraints constraints,
    Size Function(RenderBox, BoxConstraints) measure,
  ) {
    final loose = BoxConstraints(maxWidth: constraints.maxWidth);
    final a = measure(firstChild!, loose);
    final b = measure(lastChild!, loose);
    // 寬度沒有上限時（不會在面板裡發生）照一行的寬。
    final width = constraints.hasBoundedWidth ? constraints.maxWidth : a.width + _spacing + b.width;
    if (a.width + _spacing + b.width <= width) {
      final height = a.height > b.height ? a.height : b.height;
      return (
        size: constraints.constrain(Size(width, height)),
        lead: Offset(0, (height - a.height) / 2),
        tail: Offset(width - b.width, (height - b.height) / 2),
      );
    }
    return (
      size: constraints.constrain(Size(width, a.height + _runSpacing + b.height)),
      lead: Offset.zero,
      tail: Offset(width - b.width, a.height + _runSpacing),
    );
  }

  @override
  Size computeDryLayout(BoxConstraints constraints) =>
      _arrange(constraints, (child, box) => child.getDryLayout(box)).size;

  @override
  void performLayout() {
    final placed = _arrange(constraints, (child, box) {
      child.layout(box, parentUsesSize: true);
      return child.size;
    });
    (firstChild!.parentData! as _CommitRowData).offset = placed.lead;
    (lastChild!.parentData! as _CommitRowData).offset = placed.tail;
    size = placed.size;
  }

  @override
  double computeMinIntrinsicWidth(double height) {
    final a = firstChild!.getMinIntrinsicWidth(height);
    final b = lastChild!.getMinIntrinsicWidth(height);
    return a > b ? a : b;
  }

  @override
  double computeMaxIntrinsicWidth(double height) =>
      firstChild!.getMaxIntrinsicWidth(height) + _spacing + lastChild!.getMaxIntrinsicWidth(height);

  @override
  double computeMinIntrinsicHeight(double width) => getDryLayout(BoxConstraints(maxWidth: width)).height;

  @override
  double computeMaxIntrinsicHeight(double width) => computeMinIntrinsicHeight(width);

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  void paint(PaintingContext context, Offset offset) => defaultPaint(context, offset);
}

/// 拉取時本地與上游各有新的提交：選合併或變基（網頁端選單裡的那一層）。
class _PullChoice extends StatelessWidget {
  const _PullChoice({required this.choice, required this.busy, required this.onMode, required this.onCancel});

  final Json choice;
  final bool busy;
  final ValueChanged<String> onMode;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final upstream = choice['upstream'] ?? '';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '本地和 $upstream 各有新的提交（本地 ${choice['ahead'] ?? 0} 个、远程 ${choice['behind'] ?? 0} 个），无法直接快进。',
          style: TapText.sans(11.6071, height: 18.6, color: c.fg2),
        ),
        SizedBox(height: 8 * k),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            TapButton(label: '取消', small: true, onPressed: onCancel),
            SizedBox(width: 6 * k),
            TapButton(label: '合并', small: true, icon: TapIcon.gitMerge, onPressed: busy ? null : () => onMode('merge')),
            SizedBox(width: 6 * k),
            TapButton(
              label: '变基',
              small: true,
              icon: TapIcon.gitBranch,
              onPressed: busy ? null : () => onMode('rebase'),
            ),
          ],
        ),
      ],
    );
  }
}

/// 提交說明（`.commit-message`）：最矮 56、隨內容長高到六行（144），圓角 9；有焦點時框變品牌色、外面一圈淡光。Ctrl／⌘+Enter
/// 提交。
class _MessageField extends StatefulWidget {
  const _MessageField({
    required this.controller,
    required this.focusNode,
    required this.placeholder,
    required this.onChanged,
    required this.onSubmit,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final String placeholder;
  final ValueChanged<String> onChanged;
  final VoidCallback onSubmit;

  @override
  State<_MessageField> createState() => _MessageFieldState();
}

class _MessageFieldState extends State<_MessageField> {
  @override
  void initState() {
    super.initState();
    widget.focusNode.addListener(_changed);
  }

  @override
  void dispose() {
    widget.focusNode.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final focused = widget.focusNode.hasFocus;
    const size = 13.0;
    return Semantics(
      label: '提交说明',
      textField: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.focusNode.requestFocus,
        child: AnimatedContainer(
          duration: TapMotion.fast,
          constraints: BoxConstraints(minHeight: 56 * k, maxHeight: 144 * k),
          padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
          decoration: BoxDecoration(
            color: c.panelBg,
            borderRadius: BorderRadius.circular(TapSizes.radiusSm * 9 / 8 * k),
            border: Border.all(color: focused ? c.brand : c.border, width: 1 * k),
            boxShadow: [
              if (focused) BoxShadow(color: mix(c.brand, 0.12, const Color(0x00000000)), spreadRadius: 3 * k),
            ],
          ),
          child: CallbackShortcuts(
            bindings: {
              const SingleActivator(LogicalKeyboardKey.enter, control: true): widget.onSubmit,
              const SingleActivator(LogicalKeyboardKey.enter, meta: true): widget.onSubmit,
            },
            child: CupertinoTextField(
              cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
              controller: widget.controller,
              focusNode: widget.focusNode,
              decoration: null,
              padding: EdgeInsets.zero,
              minLines: 2,
              maxLines: null,
              keyboardType: TextInputType.multiline,
              style: TapText.sans(size, height: size * 1.5, color: c.fg),
              placeholder: widget.placeholder,
              placeholderStyle: TapText.sans(size, height: size * 1.5, color: c.mutedFg),
              cursorColor: c.brand,
              onChanged: widget.onChanged,
            ),
          ),
        ),
      ),
    );
  }
}

/// 持久化的推送／拉取失敗恢復條：掛載於 ChangesPanel 持久層，不因提交成功後工作區變乾淨卸載 CommitArea 而蒸發。
class GitRecoveryBar extends StatefulWidget {
  const GitRecoveryBar({
    super.key,
    required this.runner,
    required this.failure,
    this.choice,
    required this.onFailure,
    required this.onChoice,
    required this.onDismiss,
    this.onResolve,
    this.bottom = 0,
  });

  final GitRunner runner;
  final GitFailure? failure;
  final Json? choice;
  final ValueChanged<GitFailure?> onFailure;
  final ValueChanged<Json?> onChoice;
  final VoidCallback onDismiss;
  final VoidCallback? onResolve;
  final double bottom;

  @override
  State<GitRecoveryBar> createState() => _GitRecoveryBarState();
}

class _GitRecoveryBarState extends State<GitRecoveryBar> {
  var _forcePush = false;

  @override
  void initState() {
    super.initState();
    widget.runner.addListener(_changed);
  }

  @override
  void didUpdateWidget(GitRecoveryBar old) {
    super.didUpdateWidget(old);
    if (old.runner != widget.runner) {
      old.runner.removeListener(_changed);
      widget.runner.addListener(_changed);
    }
    if (old.failure != widget.failure) _forcePush = false;
  }

  @override
  void dispose() {
    widget.runner.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  Future<void> _run(String action, Map<String, Object?> body, GitDoing doing) async {
    try {
      final done = await widget.runner.run(action, body, action);
      if (!mounted) return;
      if (done.choice != null) {
        setState(() => _forcePush = false);
        widget.onFailure(null);
        widget.onChoice(done.choice);
        return;
      }
      showGitNotice(context, done.message);
      setState(() => _forcePush = false);
      widget.onFailure(null);
      widget.onChoice(null);
    } catch (error) {
      if (!mounted) return;
      setState(() => _forcePush = false);
      widget.onChoice(null);
      widget.onFailure((error: error, doing: doing));
    }
  }

  Future<void> _step(NextStep next) async {
    switch (next) {
      case NextStep.pull:
        await _run('pull', {}, GitDoing.pull);
      case NextStep.forcePush:
        setState(() => _forcePush = true);
      case NextStep.push:
        await _run('push', {'force': false}, GitDoing.push);
      case NextStep.retry:
        switch (widget.failure?.doing) {
          case GitDoing.pull:
            await _run('pull', {}, GitDoing.pull);
          case GitDoing.fetch:
            await _run('fetch', {}, GitDoing.fetch);
          default:
            await _run('push', {'force': false}, GitDoing.push);
        }
      case NextStep.fetch:
        await _run('fetch', {}, GitDoing.fetch);
      case NextStep.resolve || NextStep.commit:
        widget.onResolve?.call();
      default:
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    final failure = widget.failure;
    final choice = widget.choice;
    if (failure == null && choice == null && !_forcePush) return const SizedBox.shrink();
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final busy = widget.runner.busy != null;
    return Container(
      padding: EdgeInsets.fromLTRB(10 * k, 8 * k, 10 * k, widget.bottom > 8 * k ? widget.bottom : 8 * k),
      decoration: BoxDecoration(
        color: c.bg,
        border: Border(
          top: BorderSide(color: c.border, width: 1 * k),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (failure != null)
            Stack(
              children: [
                GitErrorView(error: failure.error, doing: failure.doing, busy: busy, onStep: _step),
                Positioned(
                  top: 2 * k,
                  right: 2 * k,
                  child: TouchHitPad(
                    enabled: touch,
                    minWidth: 36,
                    minHeight: 36,
                    child: InspIconButton(
                      icon: TapIcon.x,
                      label: '关闭提示',
                      small: true,
                      size: 14,
                      onTap: busy ? null : widget.onDismiss,
                    ),
                  ),
                ),
              ],
            ),
          if (_forcePush) ...[
            if (failure != null) SizedBox(height: 6 * k),
            ConfirmView(
              text: '将以本地的分支覆盖远程的同名分支。--force-with-lease 仅在远程没有尚未获取的提交时覆盖，否则拒绝推送。',
              action: '强制推送',
              danger: true,
              busy: busy,
              padding: EdgeInsets.zero,
              onCancel: () => setState(() => _forcePush = false),
              onConfirm: () => _run('push', {'force': true}, GitDoing.forcePush),
            ),
          ],
          if (choice != null) ...[
            if (failure != null || _forcePush) SizedBox(height: 6 * k),
            _PullChoice(
              choice: choice,
              busy: busy,
              onMode: (mode) => _run('pull', {'mode': mode}, GitDoing.pull),
              onCancel: () => widget.onChoice(null),
            ),
          ],
        ],
      ),
    );
  }
}

/// 合併、變基、拣选停在一半（或取消贮藏有衝突）時的橫幅：衝突檔案數、「中止」與「继续」。
class OperationBanner extends StatefulWidget {
  const OperationBanner({
    super.key,
    required this.status,
    required this.runner,
    required this.working,
    required this.agent,
    this.readOnly = false,
  });

  final GitStatus status;
  final GitRunner runner;
  final bool working;
  final String agent;

  /// 只顯示停在哪裡，不給繼續、跳過、中止（git 狀態這一次讀不到、畫面沿用上一次的）。
  final bool readOnly;

  @override
  State<OperationBanner> createState() => _OperationBannerState();
}

const _operationName = {'merge': '合并', 'rebase': '变基', 'cherry-pick': '拣选', 'revert': '还原'};

/// 停在一半的操作寫成一句（網頁端 BranchMenu.tsx 的 operationText）。
String operationText(GitStatus status) {
  final operation = status.operation;
  if (operation == null) return '';
  final conflicts = status.files.where((file) => file.kind == 'conflicted').length;
  final subject = operation.subject == null ? '' : ' ${operation.subject}';
  final what = switch (operation.kind) {
    'merge' => '正在合并$subject',
    'rebase' => '正在变基$subject${operation.step == null ? '' : '（${operation.step!.$1}/${operation.step!.$2}）'}',
    'cherry-pick' => '正在拣选$subject',
    _ => '正在还原$subject',
  };
  return conflicts > 0 ? '$what · $conflicts 个冲突文件' : what;
}

class _OperationBannerState extends State<OperationBanner> {
  var _aborting = false;
  ({Object error, GitDoing doing})? _failure;

  @override
  void initState() {
    super.initState();
    widget.runner.addListener(_changed);
  }

  @override
  void dispose() {
    widget.runner.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  Future<void> _act(String action) async {
    setState(() {
      _failure = null;
      _aborting = false;
    });
    try {
      final done = await widget.runner.run(action, {}, action);
      if (mounted) showGitNotice(context, done.message);
    } catch (error) {
      if (mounted) {
        setState(() => _failure = (error: error, doing: action == 'abort' ? GitDoing.abort : GitDoing.continue_));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final status = widget.status;
    final operation = status.operation;
    final conflicts = status.files.where((file) => file.kind == 'conflicted').length;
    if (operation == null && conflicts == 0) return const SizedBox.shrink();
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final name = operation == null ? '' : _operationName[operation.kind] ?? '';
    final busy = widget.runner.busy;
    return Container(
      margin: EdgeInsets.fromLTRB(10 * k, 2 * k, 10 * k, 6 * k),
      padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 10 * k),
      decoration: BoxDecoration(
        color: mix(c.destructive, 0.07, const Color(0x00000000)),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: EdgeInsets.only(top: 2 * k),
                child: TapIconView(TapIcon.gitMerge, size: 15 * k, color: c.destructive),
              ),
              SizedBox(width: 8 * k),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      operation != null ? operationText(status) : '有 $conflicts 个冲突文件没解决',
                      style: TapText.sans(12.0714, height: 18.1, weight: FontWeight.w600, color: c.fg),
                    ),
                    SizedBox(height: 2 * k),
                    Text(
                      conflicts > 0 ? '冲突文件在最上面：逐个解决，或在「⋯」里采用某一边的版本' : '冲突都解决了：点「继续」完成$name',
                      style: TapText.sans(11.1429, height: 16.7, color: c.fg2),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (widget.working) ...[SizedBox(height: 6 * k), WorkingNote(agent: widget.agent)],
          if (_aborting && !widget.readOnly) ...[
            SizedBox(height: 6 * k),
            ConfirmView(
              text: '中止$name？会回到$name之前的样子，已经解决的冲突也会丢掉。',
              action: '中止$name',
              danger: true,
              busy: busy == 'abort',
              padding: EdgeInsets.zero,
              onCancel: () => setState(() => _aborting = false),
              onConfirm: () => _act('abort'),
            ),
          ] else if (operation != null && !widget.readOnly) ...[
            SizedBox(height: 6 * k),
            Row(
              children: [
                // 中止會丟掉已解決的衝突：放在最左邊、灰字（`.git-banner-abort`），不跟「继续」擺在一起；點了先確認。
                // 按著時是灰底、--fg-2 的字，不是共用的品牌色薄染。往左 8（`margin-left: -8px`）：字跟上面的圖示對齊
                // （網頁端量的：手機、電腦的字都在橫幅左緣往右 12）。字級是文字按鈕預設的 13×縮放（以前寫成 12.5×縮放）。
                Transform.translate(
                  offset: Offset(-8 * k, 0),
                  child: TapTextButton(
                    label: '中止…',
                    color: c.mutedFg,
                    downFill: c.muted,
                    downColor: c.fg2,
                    onPressed: busy != null ? null : () => setState(() => _aborting = true),
                  ),
                ),
                const Spacer(),
                if (operation.kind == 'rebase' || operation.kind == 'cherry-pick') ...[
                  TapTextButton(label: '跳过', onPressed: busy != null ? null : () => _act('skip')),
                  SizedBox(width: 8 * k),
                ],
                TapButton(
                  label: '继续',
                  small: true,
                  primary: true,
                  spin: busy == 'continue',
                  onPressed: busy != null || conflicts > 0 ? null : () => _act('continue'),
                ),
              ],
            ),
          ],
          if (_failure case final failure?) ...[
            SizedBox(height: 6 * k),
            GitErrorView(error: failure.error, doing: failure.doing),
          ],
        ],
      ),
    );
  }
}

/// 衝突時「ours」「theirs」各是哪一邊（變基時剛好相反：ours 是變基的目標）。
({String ours, String theirs}) sideLabels(GitStatus status) {
  final operation = status.operation;
  return switch (operation?.kind) {
    'merge' => (
      ours: '保留 ${status.branch ?? '当前分支'} 的版本（ours）',
      theirs: '采用 ${operation?.subject ?? '合并进来'} 的版本（theirs）',
    ),
    'rebase' => (ours: '采用变基目标的版本（ours）', theirs: '保留你的提交的版本（theirs）'),
    'cherry-pick' => (ours: '保留当前分支的版本（ours）', theirs: '采用拣选的提交的版本（theirs）'),
    'revert' => (ours: '保留当前分支的版本（ours）', theirs: '采用还原后的版本（theirs）'),
    _ => (ours: '保留当前分支的版本（ours）', theirs: '采用贮藏里的版本（theirs）'),
  };
}

/// 一個改動檔案的「⋯」（網頁端的 fileActions）：衝突時採用某一邊或標記為已解決；放弃更改（未追蹤的檔案是刪除）要確認；
/// 還有已看與查看整個文件。
List<Widget> fileActions(
  BuildContext context,
  DropLevels levels, {
  required GitFile file,
  required GitStatus status,
  required GitRunner runner,
  required bool reviewed,
  required VoidCallback onReview,
  required VoidCallback onPreview,
  VoidCallback? onEdit,
  bool writable = true,
}) {
  final name = splitPath(file.path).name;
  Future<void> run(String action, Map<String, Object?> body) async {
    final done = await runner.run(action, body, action);
    if (context.mounted) showGitNotice(context, done.message);
  }

  void resolve(String side) => levels.choose(() {
    run('resolve', {'path': file.path, 'side': side}).catchError((Object error) {
      if (context.mounted) showGitNotice(context, '$error', error: true);
    });
  });
  final sides = sideLabels(status);
  final conflicted = file.kind == 'conflicted';
  // [writable] 是 false（git 狀態這一次讀不到、畫面沿用上一次的）時只留看的：標記已看、查看整個文件。
  return [
    if (conflicted && writable) ...[
      GitMenuItem(icon: TapIcon.check, label: '标记为已解决', onTap: () => resolve('mark')),
      GitMenuItem(icon: TapIcon.undo2, label: sides.ours, onTap: () => resolve('ours')),
      GitMenuItem(icon: TapIcon.gitMerge, label: sides.theirs, onTap: () => resolve('theirs')),
    ],
    GitMenuItem(
      icon: TapIcon.eye,
      label: reviewed ? '标为未看' : '标为已看',
      separated: conflicted && writable,
      onTap: () => levels.choose(onReview),
    ),
    if (file.kind != 'deleted')
      GitMenuItem(icon: TapIcon.fileText, label: '查看整个文件', onTap: () => levels.choose(onPreview)),
    if (file.kind != 'deleted' && !file.binary && writable && onEdit != null)
      GitMenuItem(icon: TapIcon.pencil, label: '编辑文件', onTap: () => levels.choose(onEdit)),
    if (!conflicted && writable) ...[
      if (file.kind == 'untracked')
        GitMenuItem(
          icon: TapIcon.trash2,
          label: '删除文件…',
          separated: true,
          onTap: () => levels.confirm(
            DropConfirm(
              text: '删除 $name？该文件尚未加入 git，删除后无法恢复。',
              action: '删除',
              run: () => run('discard', {
                'paths': [file.path],
              }),
            ),
          ),
        )
      else
        GitMenuItem(
          icon: TapIcon.undo2,
          label: '放弃更改…',
          separated: true,
          onTap: () => levels.confirm(
            DropConfirm(
              text: '放弃 $name 的改动？将恢复为上一次提交的内容${file.kind == 'added' ? '，这个新加入的文件会被删除' : ''}，无法撤销。',
              action: '放弃更改',
              run: () => run('discard', {
                'paths': [file.path],
              }),
            ),
          ),
        ),
    ],
  ];
}
