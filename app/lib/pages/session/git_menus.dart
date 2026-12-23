// git 操作在選單裡的每一層（「Git」分頁的提交選單、「⋯」與推送、拉取鈕，分支選單）。對應 web/src/GitMenus.tsx、GitUi.tsx 的
// NameForm 與 styles.css 的 .context-menu、git.css 的 .git-form、.git-push-*、.git-segment：
// - 點了在選單裡做（那一項轉圈，其他的先按不下）；成功就收起選單並提示。
// - 拉取時本地與上游各有新的提交：下一層選合併或變基（各帶一行說明）。
// - 推送：先看目標與要推送的提交，下面是「推送 N 个提交」；強制推送收在最後一列「其他推送方式…」的下一層，點了再確認。
// - 失敗：下一層寫原因、該怎麼辦與能直接按的下一步（重試、貯藏後繼續、拉取、推送…）。
// - 新建分支、新建標籤、貯藏是選單裡的表單，失敗的原因寫在表單下面（可以改了再送）；取消貯藏列出貯藏，點一條選怎麼恢復。
// 選單本身用 ui/drop_menu.dart（換層、確認）。內距、間隔、框線、圓角、輸入框的高是寫死的 CSS 像素（電腦上乘 desktopPx），
// 字級跟著介面大小；失敗的說明（`.git-error`）直接接在那一層裡（網頁端 1280×860 與手機量的都沒有外面的留白）。
import 'package:clock/clock.dart';
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../logic/format.dart' show relativeTime;
import '../../logic/git.dart';
import '../../logic/git_errors.dart';
import '../../state/git_runner.dart';
import '../../state/workspace.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart' show Spinner, TapButton;
import '../../ui/drop_menu.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/git_notice.dart';
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/menu_focus.dart';
import '../../ui/ui_scale.dart';
import '../../platform/text_input.dart';
import 'commit_box.dart' show GitCheck, GitErrorView, WorkingNote;

/// 一個 git 操作：正在做什麼（錯誤的文案照它）、後端的操作名稱（[gitActions] 的鍵）與內容。
class GitTask {
  const GitTask(this.doing, this.action, [this.body = const {}]);

  final GitDoing doing;
  final String action;
  final Map<String, Object?> body;

  GitTask withBody(Map<String, Object?> more) => GitTask(doing, action, {...body, ...more});

  /// 轉圈的那一顆照這個名稱找（頂欄的获取、拉取、推送）。
  String get label => doing.name;
}

const _pullTask = GitTask(GitDoing.pull, 'pull');
const _fetchTask = GitTask(GitDoing.fetch, 'fetch');

/// 重置的四種模式；--hard 是危險操作，先在選單裡確認。
const resetModes = [
  (mode: 'soft', label: '--soft', description: '仅移动分支：之后的改动保留在暂存区，可直接重新提交。'),
  (mode: 'mixed', label: '--mixed（默认）', description: '移动分支并取消暂存：之后的改动保留在工作区。'),
  (mode: 'keep', label: '--keep', description: '移动分支并保留尚未提交的改动；改动会被覆盖时拒绝重置。'),
  (mode: 'hard', label: '--hard', description: '丢弃之后的所有改动，包括尚未提交的改动，无法恢复。'),
];

/// 強制推送的確認（分支選單與這裡共用）。
String forcePushText([String? branch, String? target]) {
  final what = branch != null && target != null ? '本地的 $branch 覆盖 $target' : '本地的分支覆盖远程的同名分支';
  return '将以$what。--force-with-lease 仅在远程没有尚未获取的提交时覆盖，否则拒绝推送。';
}

/// 推送的「其他推送方式…」那一層：上面的說明與強制推送那一項。
const forcePushLead = '强制推送会以本地的提交覆盖远程，远程上其他人的提交可能丢失。';
const forcePushLabel = '强制推送（--force-with-lease）…';

/// 拉取時本地與上游各有新的提交：說明與合併、變基兩項。
({String lead, String merge, String rebase}) pullChoiceText(Map<String, dynamic> choice) {
  final upstream = choice['upstream'] ?? '';
  final ahead = choice['ahead'] ?? 0;
  final behind = choice['behind'] ?? 0;
  return (
    lead: '本地和 $upstream 各有新的提交（本地 $ahead 个、远程 $behind 个），无法直接快进。',
    merge: '将 $upstream 的 $behind 个提交合并进来，生成一个合并提交，两边的历史都保留。',
    rebase: '将本地的 $ahead 个提交接到 $upstream 之后重放，历史为一条直线；这些提交的 hash 会改变。',
  );
}

class GitMenus {
  GitMenus({
    required this.space,
    required this.session,
    required this.runner,
    required this.working,
    required this.agent,
    required this.onChanges,
    required this.context,
    this.look = GitItemLook.context,
  });

  /// 這些層裡的項目長什麼樣（分支選單裡照它的樣子）。
  final GitItemLook look;
  final ServerSpace space;
  final String session;
  final GitRunner runner;
  final bool working;
  final String agent;

  /// 打開「改动」：處理衝突，或（compose）寫提交說明。
  final void Function({bool compose}) onChanges;

  /// 提示畫在哪（面板還在不在）。
  final BuildContext Function() context;

  /// 成功：提示那一句話，有後續要處理的另外提示。
  void announce(GitDone done) {
    final host = context();
    if (!host.mounted) return;
    showGitNotice(host, done.message);
    final warning = done.warningError;
    if (warning != null) showGitNotice(host, warning.message, error: true);
  }

  /// 在選單裡做一個操作：成功收起並提示；要選合併或變基、失敗時換到下一層（[replace] 時換掉現在這一層）。[onFailure]：
  /// 表單自己把失敗的原因寫在下面，不推進一層。
  Future<void> attempt(
    GitTask task,
    DropLevels levels, {
    bool replace = false,
    void Function(Object error)? onFailure,
  }) async {
    void go(DropLevel level) {
      if (!levels.open) return;
      replace ? levels.replace(level) : levels.push(level);
    }

    try {
      final done = await runner.run(task.action, task.body, task.label);
      if (done.choice != null) return go(pull(done.choice!));
      announce(done);
      if (levels.open) levels.close();
    } catch (error) {
      if (onFailure != null) {
        onFailure(error);
      } else {
        go(failed(task, error));
      }
    }
  }

  /// 先確認再做（做完自己收起或換層）。
  void confirm(
    DropLevels levels,
    GitTask task, {
    required String text,
    required String action,
    bool danger = true,
    bool replace = false,
  }) => levels.confirm(
    DropConfirm(
      text: text,
      action: action,
      danger: danger,
      manual: true,
      run: () => attempt(task, levels, replace: replace),
    ),
  );

  /// 失敗那一層的下一步（重試、貯藏後繼續、拉取、推送…）。
  void step(GitTask work, NextStep next, DropLevels levels) {
    switch (next) {
      case NextStep.retry:
        attempt(work, levels, replace: true);
      case NextStep.forceDelete || NextStep.forceResolve:
        final text = forceStepText(next, name: work.body['name'] as String?, path: work.body['path'] as String?);
        confirm(levels, work.withBody({'force': true}), text: text.confirm, action: text.action, replace: true);
      case NextStep.autostash:
        attempt(work.withBody({'autostash': true}), levels, replace: true);
      case NextStep.pull:
        attempt(_pullTask, levels, replace: true);
      case NextStep.fetch:
        attempt(_fetchTask, levels, replace: true);
      case NextStep.push:
        levels.replace(push());
      case NextStep.forcePush:
        confirm(
          levels,
          const GitTask(GitDoing.forcePush, 'push', {'force': true}),
          text: forcePushText(),
          action: '强制推送',
          replace: true,
        );
      case NextStep.commit:
        levels.close();
        onChanges(compose: true);
      case NextStep.resolve:
        levels.close();
        onChanges();
    }
  }

  /// 這一層的外框：有操作在做時整層先按不下。
  Widget _level(Widget Function(bool busy) builder) => ListenableBuilder(
    listenable: runner,
    builder: (context, _) => AbsorbPointer(absorbing: runner.busy != null, child: builder(runner.busy != null)),
  );

  /// 失敗：原因、該怎麼辦與能直接按的下一步。
  DropLevel failed(GitTask work, Object error) => DropLevel(
    title: '未完成',
    form: true,
    builder: (context, levels) => _level(
      (busy) => GitErrorView(error: error, doing: work.doing, busy: busy, onStep: (next) => step(work, next, levels)),
    ),
  );

  /// 拉取時本地與上游各有新的提交：選合併或變基。
  DropLevel pull(Map<String, dynamic> choice) {
    final text = pullChoiceText(choice);
    GitTask mode(String value) => GitTask(GitDoing.pull, 'pull', {'mode': value});
    return DropLevel(
      title: '拉取',
      builder: (context, levels) => _level(
        (_) => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            GitMenuLead(text.lead),
            if (working)
              Padding(
                // `.git-working` 的外距 2 10 6。
                padding: const EdgeInsets.fromLTRB(10, 2, 10, 6) * cssPx(context),
                child: WorkingNote(agent: agent),
              ),
            GitMenuItem(
              look: look,
              icon: TapIcon.gitMerge,
              label: '合并',
              note: text.merge,
              run: () => attempt(mode('merge'), levels),
            ),
            GitMenuItem(
              look: look,
              icon: TapIcon.gitBranch,
              label: '变基',
              note: text.rebase,
              run: () => attempt(mode('rebase'), levels),
            ),
          ],
        ),
      ),
    );
  }

  /// 推送：目標與要推送的提交，下面是推送；強制推送收在最後一列「其他推送方式…」的下一層。
  DropLevel push([String? branch]) =>
      DropLevel(title: '推送', form: true, builder: (context, levels) => _level((_) => pushBody(levels, branch)));

  /// 推送那一層的內容（頂欄的推送鈕一打開就是它）。
  Widget pushBody(DropLevels levels, [String? branch]) => PushPreview(
    key: ValueKey('push-$branch'),
    space: space,
    session: session,
    branch: branch,
    working: working,
    agent: agent,
    builder: (info) => Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GitMenuItem(
          look: look,
          icon: TapIcon.arrowUpFromLine,
          label: info.commits > 0 ? '推送 ${info.commits}${info.more ? '+' : ''} 个提交' : '推送',
          disabled: info.commits == 0 && !info.isNew,
          primary: look != GitItemLook.context,
          run: () => attempt(
            GitTask(GitDoing.push, 'push', {'branch': branch, 'force': false, 'remote': info.remote}),
            levels,
          ),
        ),
        GitMenuItem(
          look: look,
          label: '其他推送方式…',
          separated: true,
          chevron: true,
          onTap: () => levels.push(
            DropLevel(
              title: '其他推送方式',
              builder: (context, levels) => _level(
                (_) => Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const GitMenuLead(forcePushLead),
                    GitMenuItem(
                      look: look,
                      icon: TapIcon.arrowUpFromLine,
                      label: forcePushLabel,
                      danger: true,
                      onTap: () => confirm(
                        levels,
                        GitTask(GitDoing.forcePush, 'push', {'branch': branch, 'force': true}),
                        text: forcePushText(info.branch, info.target),
                        action: '强制推送',
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    ),
  );

  /// 從某個提交（或分支）新建分支。[note] 是名稱下面那一行（「以 a09cf76 作为最后一个提交」「从 main 创建」）。
  DropLevel branchForm({String? start, required String note, String placeholder = '例如 fix/search'}) => DropLevel(
    title: '新建分支',
    form: true,
    builder: (context, levels) => _level(
      (busy) => _Form(
        menus: this,
        levels: levels,
        busy: busy,
        label: '分支名称',
        placeholder: placeholder,
        note: note,
        action: '创建',
        checkout: true,
        task: (name, extra) =>
            GitTask(GitDoing.create, 'createBranch', {'name': name, 'start': start, 'checkout': extra.checkout}),
      ),
    ),
  );

  /// 在某個提交上新建標籤。
  DropLevel tagForm(String hash) => DropLevel(
    title: '新建标签',
    form: true,
    builder: (context, levels) => _level(
      (busy) => _Form(
        menus: this,
        levels: levels,
        busy: busy,
        label: '标签名称',
        placeholder: '例如 v1.2.0',
        note: '打在 ${shortHash(hash)} 上',
        action: '新建',
        message: '说明（可选，填写后为附注标签）',
        task: (name, extra) => GitTask(GitDoing.tag, 'tag', {'name': name, 'hash': hash, 'message': extra.message}),
      ),
    ),
  );

  DropLevel get stashForm => DropLevel(
    title: '贮藏更改',
    form: true,
    builder: (context, levels) => _level(
      (busy) => _Form(
        menus: this,
        levels: levels,
        busy: busy,
        label: '说明（可选）',
        placeholder: '例如 首页样式调整中',
        note: '将工作区的改动暂存起来，工作区恢复到上一次提交的状态；之后可通过「取消贮藏」恢复。',
        action: '贮藏',
        check: '包括尚未加入 git 的新文件',
        allowEmpty: true,
        mono: false,
        task: (message, extra) => GitTask(GitDoing.stash, 'stash', {'message': message, 'untracked': extra.check}),
      ),
    ),
  );

  DropLevel get unstash => DropLevel(
    title: '取消贮藏',
    form: true,
    builder: (context, levels) => _level((_) => _StashList(menus: this, levels: levels)),
  );
}

/// 選單的一項長什麼樣：右鍵選單（`.context-menu [role=menuitem]`：13.5 的字、主要字色、右邊的小字等寬）；分支選單的浮層
/// （`.git-menu-item`：13 的字、次要字色、至少 --hit 高）；分支選單在手機的那一頁（至少 46 高、14 的字）。
enum GitItemLook { context, menu, sheet }

/// 選單的一項（`.context-menu [role=menuitem]`）：圖示（15，沒有時留出寬度）、名稱，右邊可以放小字（等寬）或箭頭；
/// [note] 是名稱下面換行的說明。[run] 是要等的操作（做的時候圖示換成轉圈）。觸控時至少 44 高。
class GitMenuItem extends StatefulWidget {
  const GitMenuItem({
    super.key,
    required this.label,
    this.icon,
    this.hint,
    this.note,
    this.chevron = false,
    this.separated = false,
    this.danger = false,
    this.disabled = false,
    this.onTap,
    this.run,
    this.look = GitItemLook.context,
    this.primary = false,
  });

  /// 分支選單裡的樣子（`.git-menu-item`）；不然是右鍵選單的（`.context-menu`）。
  final GitItemLook look;

  /// 推送的主要那一項：品牌色。
  final bool primary;

  final TapIcon? icon;
  final String label;
  final String? hint;
  final String? note;
  final bool chevron;
  final bool separated;
  final bool danger;
  final bool disabled;
  final VoidCallback? onTap;
  final Future<void> Function()? run;

  @override
  State<GitMenuItem> createState() => _GitMenuItemState();
}

class _GitMenuItemState extends State<GitMenuItem> {
  var _down = false;
  var _over = false;
  var _busy = false;

  Future<void> _tap() async {
    final run = widget.run;
    if (run == null) return widget.onTap?.call();
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await run();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => MenuItemFocus(
    enabled: !widget.disabled,
    onTap: widget.disabled ? null : _tap,
    builder: (focused) => _build(context, focused),
  );

  /// [focused]：用鍵盤移到這一項（跟滑過一樣是淡灰底、字深，網頁端 `.context-menu [role=menuitem]`、`.git-menu-item` 的
  /// `:focus-visible`）。
  Widget _build(BuildContext context, bool focused) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    final enabled = !widget.disabled;
    final look = widget.look;
    final lit = _down || (!touch && _over) || focused;
    final color = widget.danger
        ? c.destructive
        : widget.primary
        ? c.brand
        : look == GitItemLook.context || (lit && enabled)
        ? c.fg
        : c.fg2;
    final iconColor = widget.danger
        ? c.destructive
        : widget.primary
        ? c.brand
        : c.mutedFg;
    final size = switch (look) {
      GitItemLook.context => 11.8,
      GitItemLook.menu => 11.5,
      GitItemLook.sheet => 12.5,
    };
    final minHeight = switch (look) {
      GitItemLook.context => touch ? 34.0 : 30 * 13 / 14,
      GitItemLook.menu => touch ? 33.0 : 30 * desktopPx,
      GitItemLook.sheet => 42.0,
    };
    final note = widget.note;
    final row = Semantics(
      container: true,
      button: true,
      enabled: enabled,
      label: [widget.label, ?widget.hint, ?note].join(' '),
      onTap: enabled ? _tap : null,
      excludeSemantics: true,
      child: MouseRegion(
        onEnter: (_) => setState(() => _over = true),
        onExit: (_) => setState(() => _over = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: enabled ? (_) => setState(() => _down = true) : null,
          onTapCancel: () => setState(() => _down = false),
          onTapUp: (_) => setState(() => _down = false),
          onTap: enabled ? _tap : null,
          child: Opacity(
            opacity: enabled ? 1 : 0.45,
            child: Container(
              constraints: BoxConstraints(minHeight: minHeight),
              padding: EdgeInsets.symmetric(horizontal: 10 * px, vertical: note == null ? 0 : 7 * px),
              decoration: BoxDecoration(
                color: enabled && _down
                    ? c.fg.withValues(alpha: 0.09)
                    : (enabled && ((!touch && _over) || focused) ? c.muted : null),
                borderRadius: BorderRadius.circular(
                  (look == GitItemLook.context ? TapSizes.radiusXs * 6 / 5 : TapSizes.radiusSm) * px,
                ),
              ),
              child: Row(
                crossAxisAlignment: note == null ? CrossAxisAlignment.center : CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: EdgeInsets.only(top: note == null ? 0 : 2 * px),
                    child: SizedBox(
                      width: 15 * px,
                      height: 15 * px,
                      child: _busy
                          ? Spinner(size: 15 * px, color: iconColor)
                          : widget.icon == null
                          ? null
                          : TapIconView(widget.icon!, size: 15 * px, color: iconColor),
                    ),
                  ),
                  SizedBox(width: 10 * px),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          widget.label,
                          maxLines: note == null ? 1 : null,
                          overflow: note == null ? TextOverflow.ellipsis : null,
                          style: TapText.sans(
                            size,
                            height: size * 1.5,
                            weight: widget.primary ? FontWeight.w500 : FontWeight.w400,
                            color: color,
                          ),
                        ),
                        if (note != null) ...[
                          SizedBox(height: 2 * px),
                          Text(note, style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg)),
                        ],
                      ],
                    ),
                  ),
                  if (widget.hint != null) ...[
                    SizedBox(width: 16 * px),
                    Text(
                      widget.hint!,
                      style: look == GitItemLook.context
                          ? TapText.mono(10.6786, height: 16, color: c.mutedFg)
                          : TapText.sans(10.6786, height: 16, color: c.mutedFg),
                    ),
                  ],
                  if (widget.chevron) ...[
                    SizedBox(width: 10 * px),
                    Opacity(
                      opacity: 0.7,
                      child: TapIconView(TapIcon.chevronRight, size: 14 * px, color: c.mutedFg),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
    if (!widget.separated) return row;
    // 上面隔 9，線在這一項上面 5（左右各縮 8）。
    return Padding(
      padding: EdgeInsets.only(top: 9 * px),
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          row,
          Positioned(
            left: 8 * px,
            right: 8 * px,
            top: -5 * px,
            child: Container(height: px, color: c.border),
          ),
        ],
      ),
    );
  }
}

/// 一層標題下面的說明（`.context-lead`）。
class GitMenuLead extends StatelessWidget {
  const GitMenuLead(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(10 * k, 2 * k, 10 * k, 6 * k),
      child: Text(text, style: TapText.sans(11.1429, height: 16.7143, color: TapTheme.colorsOf(context).mutedFg)),
    );
  }
}

/// 選單裡的一句話（`.git-menu-empty`：正在讀、沒有東西）。
class GitMenuEmpty extends StatelessWidget {
  const GitMenuEmpty(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
      child: Text(text, style: TapText.sans(11.6071, height: 18.5714, color: TapTheme.colorsOf(context).mutedFg)),
    );
  }
}

/// 分段選擇（`.git-segment`）：淺灰軌道裡選中的一段浮起來。
class GitSegment<T> extends StatelessWidget {
  const GitSegment({super.key, required this.label, required this.items, required this.value, required this.onChanged});

  final String label;
  final List<(T, String)> items;
  final T value;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    return Semantics(
      label: label,
      explicitChildNodes: true,
      child: Container(
        padding: EdgeInsets.all(2 * px),
        decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm * px)),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final (index, (id, name)) in items.indexed) ...[
              if (index > 0) SizedBox(width: 2 * px),
              FocusTap(
                onTap: () => onChanged(id),
                radius: TapSizes.radiusXs * 6 / 5 * px,
                unit: px,
                child: Semantics(
                  container: true,
                  inMutuallyExclusiveGroup: true,
                  checked: id == value,
                  label: name,
                  onTap: () => onChanged(id),
                  excludeSemantics: true,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => onChanged(id),
                    child: Container(
                      height: 24 * 13 / 14,
                      padding: EdgeInsets.symmetric(horizontal: 9 * px),
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: id == value ? (theme.dark ? c.borderStrong : c.panelBg) : null,
                        borderRadius: BorderRadius.circular(TapSizes.radiusXs * 6 / 5 * px),
                        boxShadow: id == value && !theme.dark
                            ? [
                                BoxShadow(
                                  color: const Color(0x1a141413),
                                  offset: Offset(0, 1 * px),
                                  blurRadius: 2 * px,
                                ),
                                BoxShadow(color: c.border, spreadRadius: 1 * px),
                              ]
                            : null,
                      ),
                      child: Text(
                        name,
                        style: TapText.sans(11.1429, height: 16.7143, color: id == value ? c.fg : c.mutedFg),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

// ---------- 推送 ----------

typedef PushInfo = ({String branch, String target, int commits, bool more, bool isNew, String? remote});

/// 推送前看要推送什麼：目標與要推送的提交（`@{u}..HEAD`）；還沒有上游時推送後設為上游，有好幾個遠端時先選推到哪一個。
/// 下面的推送、強制推送由呼叫的一方畫（[builder]）。
class PushPreview extends StatefulWidget {
  const PushPreview({
    super.key,
    required this.space,
    required this.session,
    required this.working,
    required this.agent,
    required this.builder,
    this.branch,
  });

  final ServerSpace space;
  final String session;
  final String? branch;
  final bool working;
  final String agent;
  final Widget Function(PushInfo info) builder;

  @override
  State<PushPreview> createState() => _PushPreviewState();
}

class _PushPreviewState extends State<PushPreview> {
  Map<String, dynamic>? _data;
  Object? _error;
  String? _remote;

  @override
  void initState() {
    super.initState();
    final branch = widget.branch;
    gitGet<Map<String, dynamic>>(
      widget.space,
      '${gitBase(widget.session)}/push-preview${branch == null ? '' : '?branch=${Uri.encodeQueryComponent(branch)}'}',
    ).then(
      (json) {
        if (mounted) setState(() => _data = json);
      },
      onError: (Object error) {
        if (mounted) setState(() => _error = error);
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    if (_error != null) return GitErrorView(error: _error!, doing: GitDoing.push);
    final data = _data;
    if (data == null) return const GitMenuEmpty('正在读取要推送的提交…');
    final commits = [
      for (final item in data['commits'] as List? ?? const [])
        if (item is Map) LogCommit.fromJson(item.cast<String, dynamic>()),
    ];
    final branch = data['branch'] as String? ?? '';
    final isNew = data['new'] == true;
    final remotes = [...(data['remotes'] as List? ?? const []).whereType<String>()];
    final target = isNew && _remote != null ? '$_remote/$branch' : (data['target'] as String? ?? '');
    final now = clock.now().millisecondsSinceEpoch;
    final strong = TapText.mono(12.0714, height: 18.1071, weight: FontWeight.w600, color: c.fg);
    final note = TapText.sans(11.1429, height: 16.7143, color: c.mutedFg);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(10 * k, 6 * k, 10 * k, 4 * k),
          child: Wrap(
            spacing: 8 * k,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(branch, style: strong),
              ExcludeSemantics(
                child: Text('→', style: TapText.sans(12.0714, height: 18.1071, color: c.mutedFg)),
              ),
              Text(target, style: strong),
            ],
          ),
        ),
        if (isNew)
          Padding(
            padding: EdgeInsets.fromLTRB(10 * k, 0, 10 * k, 6 * k),
            child: Text('尚无上游：推送后将 $target 设为上游。', style: note),
          ),
        if (isNew && remotes.length > 1)
          Padding(
            padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
            child: Align(
              alignment: Alignment.centerLeft,
              child: GitSegment<String>(
                label: '推送到哪个远程',
                items: [for (final name in remotes) (name, name)],
                value: _remote ?? (data['remote'] as String? ?? ''),
                onChanged: (name) => setState(() => _remote = name),
              ),
            ),
          ),
        if (commits.isNotEmpty)
          Semantics(
            label: '要推送的提交',
            explicitChildNodes: true,
            child: Container(
              margin: EdgeInsets.fromLTRB(10 * k, 0, 10 * k, 6 * k),
              // min(32vh, 220px)。
              constraints: BoxConstraints(
                maxHeight: (MediaQuery.sizeOf(context).height * 0.32).clamp(0, 220 * k).toDouble(),
              ),
              decoration: BoxDecoration(
                border: Border(
                  top: BorderSide(color: c.border, width: k),
                  bottom: BorderSide(color: c.border, width: k),
                ),
              ),
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final (index, commit) in commits.indexed)
                      Container(
                        padding: EdgeInsets.symmetric(horizontal: 2 * k, vertical: 8 * k),
                        decoration: BoxDecoration(
                          border: index == 0
                              ? null
                              : Border(
                                  top: BorderSide(color: c.border, width: k),
                                ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              commit.subject.isEmpty ? '（无说明）' : commit.subject,
                              style: TapText.sans(12.0714, height: 17.5036, color: c.fg),
                            ),
                            SizedBox(height: 2 * k),
                            Text.rich(
                              TextSpan(
                                children: [
                                  TextSpan(
                                    text: shortHash(commit.hash),
                                    style: TapText.mono(10.6786, height: 16, color: c.mutedFg),
                                  ),
                                  TextSpan(text: ' · ${commit.author} · ${relativeTime(commit.at * 1000, now)}'),
                                ],
                              ),
                              style: TapText.sans(10.6786, height: 16, color: c.mutedFg),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ),
          )
        else
          GitMenuEmpty(isNew ? '无新提交：推送将在远程建立同名分支。' : '无待推送的提交。'),
        if (data['more'] == true)
          Padding(
            padding: EdgeInsets.fromLTRB(10 * k, 0, 10 * k, 6 * k),
            child: Text('只列出最近 100 个提交。', style: note),
          ),
        if (widget.working)
          Padding(
            padding: EdgeInsets.fromLTRB(10 * k, 2 * k, 10 * k, 6 * k),
            child: WorkingNote(agent: widget.agent),
          ),
        widget.builder((
          branch: branch,
          target: target,
          commits: commits.length,
          more: data['more'] == true,
          isNew: isNew,
          remote: _remote,
        )),
      ],
    );
  }
}

// ---------- 選單裡的表單 ----------

typedef _FormExtra = ({bool checkout, bool check, String message});

/// 表單的輸入框（`.git-form input`、`textarea`）：最矮 38、內距 7 10、圓角 8；有焦點時框變品牌色、外面一圈淡光（3）。
/// 這些都是 CSS 像素（電腦上乘 desktopPx）；字是 `--field-font`（14u）。
class GitInput extends StatefulWidget {
  const GitInput({
    super.key,
    required this.controller,
    required this.label,
    this.placeholder,
    this.mono = true,
    this.lines = 1,
    this.autofocus = false,
    this.onSubmitted,
  });

  final TextEditingController controller;
  final String label;
  final String? placeholder;
  final bool mono;
  final int lines;
  final bool autofocus;
  final VoidCallback? onSubmitted;

  @override
  State<GitInput> createState() => _GitInputState();
}

class _GitInputState extends State<GitInput> {
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    _focus.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final focused = _focus.hasFocus;
    final k = cssPx(context);
    final style = widget.mono
        ? TapText.mono(13, height: 19.5, color: c.fg)
        : TapText.sans(13, height: 19.5, color: c.fg);
    return Semantics(
      label: widget.label,
      textField: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _focus.requestFocus,
        child: AnimatedContainer(
          duration: TapMotion.fast,
          constraints: BoxConstraints(minHeight: 38 * k),
          decoration: BoxDecoration(
            color: c.bg,
            borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            border: Border.all(color: focused ? c.brand.withValues(alpha: 0.55) : c.border, width: k),
            boxShadow: [if (focused) BoxShadow(color: c.brand.withValues(alpha: 0.12), spreadRadius: 3 * k)],
          ),
          child: CupertinoTextField(
            controller: widget.controller,
            focusNode: _focus,
            autofocus: widget.autofocus,
            decoration: null,
            padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 7 * k),
            style: style,
            placeholder: widget.placeholder,
            placeholderStyle: style.copyWith(color: c.mutedFg),
            cursorColor: c.brand,
            minLines: widget.lines,
            maxLines: widget.lines == 1 ? 1 : 6,
            autocorrect: false,
            enableSuggestions: platformEnableSuggestions(),
            textCapitalization: TextCapitalization.none,
            textInputAction: widget.lines == 1 ? TextInputAction.done : TextInputAction.newline,
            onSubmitted: widget.lines == 1 ? (_) => widget.onSubmitted?.call() : null,
          ),
        ),
      ),
    );
  }
}

/// 新建分支、標籤、貯藏的表單（網頁端的 NameForm 與 useSubmit）：名稱、說明、勾選；按 Enter 或動作鍵送出，在選單裡轉圈；
/// 成功就收起選單，失敗把原因寫在表單下面（可以改了再送）。電腦上一打開就能打字；觸控時不自己叫出鍵盤。
class _Form extends StatefulWidget {
  const _Form({
    required this.menus,
    required this.levels,
    required this.busy,
    required this.label,
    required this.placeholder,
    required this.note,
    required this.action,
    required this.task,
    this.checkout = false,
    this.check,
    this.message,
    this.allowEmpty = false,
    this.mono = true,
  });

  final GitMenus menus;
  final DropLevels levels;
  final bool busy;
  final String label;
  final String placeholder;
  final String note;
  final String action;

  /// 「创建后切换到该分支」的勾選。
  final bool checkout;

  /// 另一個勾選的名稱（貯藏的「包括尚未加入 git 的新文件」）。
  final String? check;

  /// 多行說明的名稱（標籤的說明）。
  final String? message;

  /// 名稱可以留空（例如貯藏的說明）。
  final bool allowEmpty;
  final bool mono;
  final GitTask Function(String name, _FormExtra extra) task;

  @override
  State<_Form> createState() => _FormState();
}

class _FormState extends State<_Form> {
  final _name = TextEditingController();
  final _message = TextEditingController();
  var _checkout = true;
  var _check = false;
  ({Object error, GitTask work})? _failure;

  @override
  void initState() {
    super.initState();
    _name.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _name.dispose();
    _message.dispose();
    super.dispose();
  }

  void _send(GitTask work) {
    setState(() => _failure = null);
    widget.menus.attempt(
      work,
      widget.levels,
      onFailure: (error) {
        if (mounted) setState(() => _failure = (error: error, work: work));
      },
    );
  }

  void _submit() {
    final name = _name.text.trim();
    if ((name.isEmpty && !widget.allowEmpty) || widget.busy) return;
    _send(widget.task(name, (checkout: _checkout, check: _check, message: _message.text)));
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final k = cssPx(context);
    final label = TapText.sans(11.6071, height: 17.4107, color: c.fg2);
    final ready = _name.text.trim().isNotEmpty || widget.allowEmpty;
    final failure = _failure;
    return ConstrainedBox(
      // 表單那一層是 `.context-menu.is-form`：320 寬，扣掉框 2、內距 8 是 310（CSS 像素）。
      constraints: BoxConstraints(minWidth: 310 * k),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            // `.context-menu.is-form .git-form` 的內距 4 6 6；欄位之間 10、名稱與輸入框之間 5。
            padding: EdgeInsets.fromLTRB(6 * k, 4 * k, 6 * k, 6 * k),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ExcludeSemantics(child: Text(widget.label, style: label)),
                SizedBox(height: 5 * k),
                GitInput(
                  controller: _name,
                  label: widget.label,
                  placeholder: widget.placeholder,
                  mono: widget.mono,
                  autofocus: !touch,
                  onSubmitted: _submit,
                ),
                SizedBox(height: 10 * k),
                Text(widget.note, style: TapText.sans(11.1429, height: 17.2714, color: c.mutedFg)),
                if (widget.message != null) ...[
                  SizedBox(height: 10 * k),
                  ExcludeSemantics(child: Text(widget.message!, style: label)),
                  SizedBox(height: 5 * k),
                  GitInput(controller: _message, label: widget.message!, mono: false, lines: 2),
                ],
                if (widget.check != null) ...[
                  SizedBox(height: 10 * k),
                  GitCheck(
                    value: _check,
                    label: widget.check!,
                    size: 11.6071,
                    onChanged: (value) => setState(() => _check = value),
                  ),
                ],
                if (widget.checkout) ...[
                  SizedBox(height: 10 * k),
                  GitCheck(
                    value: _checkout,
                    label: '创建后切换到该分支',
                    size: 11.6071,
                    onChanged: (value) => setState(() => _checkout = value),
                  ),
                ],
                // 欄位之間的 10 加上 `.git-confirm-actions` 的 margin-top 8。
                SizedBox(height: 18 * k),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TapButton(label: '取消', small: true, onPressed: widget.levels.pop),
                    SizedBox(width: 8 * k),
                    TapButton(
                      label: widget.action,
                      small: true,
                      primary: true,
                      spin: widget.busy,
                      onPressed: ready && !widget.busy ? _submit : null,
                    ),
                  ],
                ),
              ],
            ),
          ),
          // 失敗的原因緊接在表單下面（網頁端 useSubmit 的 view）。
          if (failure != null)
            GitErrorView(
              error: failure.error,
              doing: failure.work.doing,
              busy: widget.busy,
              onStep: (next) =>
                  next == NextStep.retry ? _send(failure.work) : widget.menus.step(failure.work, next, widget.levels),
            ),
        ],
      ),
    );
  }
}

/// 取消貯藏：列出貯藏，點一條推進到它的動作（恢復並刪除、恢復並保留、刪除）。
class _StashList extends StatefulWidget {
  const _StashList({required this.menus, required this.levels});

  final GitMenus menus;
  final DropLevels levels;

  @override
  State<_StashList> createState() => _StashListState();
}

class _StashListState extends State<_StashList> {
  List<Map<String, dynamic>>? _list;
  Object? _error;

  @override
  void initState() {
    super.initState();
    gitGet<List<dynamic>>(widget.menus.space, '${gitBase(widget.menus.session)}/stash').then(
      (json) {
        if (!mounted) return;
        setState(
          () => _list = [
            for (final item in json)
              if (item is Map) item.cast<String, dynamic>(),
          ],
        );
      },
      onError: (Object error) {
        if (mounted) setState(() => _error = error);
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final menus = widget.menus;
    final levels = widget.levels;
    if (_error != null) return GitErrorView(error: _error!, doing: GitDoing.unstash);
    final list = _list;
    if (list == null) return const GitMenuEmpty('正在读取贮藏…');
    if (list.isEmpty) return const GitMenuEmpty('暂无贮藏记录。');
    final now = clock.now().millisecondsSinceEpoch;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final entry in list)
          () {
            final index = (entry['index'] as num?)?.toInt() ?? 0;
            final message = entry['message'] as String? ?? '';
            final name = 'stash@{$index}';
            GitTask work(String action) => GitTask(GitDoing.unstash, 'unstash', {'index': index, 'action': action});
            return GitMenuItem(
              look: menus.look,
              icon: TapIcon.archive,
              label: message,
              note: '$name · ${relativeTime(((entry['at'] as num?)?.toInt() ?? 0) * 1000, now)}',
              chevron: true,
              onTap: () => levels.push(
                DropLevel(
                  title: name,
                  builder: (context, levels) => menus._level(
                    (_) => Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        GitMenuLead(message),
                        GitMenuItem(
                          look: menus.look,
                          icon: TapIcon.archiveRestore,
                          label: '恢复并删除贮藏',
                          note: '改动回到工作区，这条贮藏随之删除。',
                          run: () => menus.attempt(work('pop'), levels),
                        ),
                        GitMenuItem(
                          look: menus.look,
                          icon: TapIcon.archiveRestore,
                          label: '恢复并保留贮藏',
                          note: '改动回到工作区，这条贮藏仍然保留。',
                          run: () => menus.attempt(work('apply'), levels),
                        ),
                        GitMenuItem(
                          look: menus.look,
                          icon: TapIcon.trash2,
                          label: '删除贮藏…',
                          separated: true,
                          onTap: () => menus.confirm(
                            levels,
                            work('drop'),
                            text: '删除 $name「$message」？其中的改动将丢失，无法恢复。',
                            action: '删除',
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          }(),
      ],
    );
  }
}
