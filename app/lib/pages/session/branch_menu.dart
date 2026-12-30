// 分支選單（對應 IntelliJ 狀態列的分支小工具）。對應 web/src/BranchMenu.tsx 與 git.css 的 .git-search、.git-menu-item、
// .git-branch-row、.git-menu-heading、.git-menu-operation：
// - 頂端搜尋同時篩選分支與操作；操作從推送…開始，接著是更新代码、提取远程分支、提交代码…、新建分支…；再來是本地分支與
//   遠端分支（不搜尋時每一類先列 80 個）。
// - 點分支推進到它的動作清單（切換、合併、變基、更新、推送、新建、刪除）；合併、變基、刪除先確認。
// - 推送、拉取時選合併或變基、失敗的原因與下一步、新建分支的表單都是選單裡的下一層（git_menus.dart）。
// 電腦是分支按鈕旁的浮層（DropMenu）；手機是佔滿畫面的一頁（LevelsPage），第二層在同一頁裡。
import 'package:clock/clock.dart';
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/services.dart'
    show KeyDownEvent, KeyRepeatEvent, LogicalKeyboardKey, TextCapitalization, TextInputAction;
import 'package:flutter/widgets.dart';

import '../../logic/format.dart' show relativeTime;
import '../../logic/git.dart';
import '../../logic/git_errors.dart';
import '../../logic/git_tags.dart';
import '../../state/git_runner.dart';
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart' show TapButton, mix;
import '../../ui/cursor_blink.dart';
import '../../ui/drop_menu.dart';
import '../../ui/icon.dart';
import '../../ui/ui_scale.dart';
import 'commit_box.dart' show WorkingNote, operationText;
import '../../platform/text_input.dart';
import 'git_menus.dart';
import 'git_tags_panel.dart';

/// 分支多的倉庫不搜尋時每一類先列這麼多。
const _listLimit = 80;

int _int(Object? value) => value is num ? value.toInt() : 0;

/// 本地分支（`GET /sessions/{id}/git/branches` 的 local）。時間是 Unix 秒。
class LocalBranch {
  LocalBranch(Map<String, dynamic> json)
    : name = json['name'] as String? ?? '',
      current = json['current'] == true,
      upstream = json['upstream'] as String?,
      ahead = _int(json['ahead']),
      behind = _int(json['behind']),
      at = _int(json['at']),
      subject = json['subject'] as String? ?? '',
      worktree = json['worktree'] as String?;

  final String name;
  final bool current;
  final String? upstream;
  final int ahead;
  final int behind;
  final int at;
  final String subject;

  /// 在另一個工作樹裡簽出（那個工作樹的路徑）。
  final String? worktree;
}

/// 遠端分支：[name] 是 origin/main，[branch] 是 main。
class RemoteBranch {
  RemoteBranch(Map<String, dynamic> json)
    : name = json['name'] as String? ?? '',
      branch = json['branch'] as String? ?? '',
      at = _int(json['at']),
      subject = json['subject'] as String? ?? '';

  final String name;
  final String branch;
  final int at;
  final String subject;
}

class BranchMenu extends StatefulWidget {
  const BranchMenu({
    super.key,
    required this.menus,
    required this.levels,
    required this.status,
    required this.sheet,
    this.readOnly = false,
  });

  /// 這個選單的各層（項目的樣子照浮層或手機那一頁）。
  final GitMenus menus;
  final DropLevels levels;
  final GitStatus status;

  /// 手機的一頁；不然是電腦的浮層。
  final bool sheet;

  /// 非控制端僅允許唯讀查看分支資訊，隱藏或停用會修改倉庫的操作。
  final bool readOnly;

  @override
  State<BranchMenu> createState() => _BranchMenuState();
}

class _BranchMenuState extends State<BranchMenu> {
  final _query = TextEditingController();
  final _focus = FocusNode();
  final _itemKeys = <int, GlobalKey>{};
  List<LocalBranch>? _local;
  List<RemoteBranch> _remote = const [];
  String? _error;
  final _tagsCache = GitTagsCache();
  bool? _tagsSupported;
  var _tagSeq = 0;
  var _picked = 0;
  var _loadSeq = 0;

  GitMenus get _menus => widget.menus;
  DropLevels get _levels => widget.levels;
  GitItemLook get _look => _menus.look;

  @override
  void initState() {
    super.initState();
    _query.addListener(() => setState(() => _picked = 0));
    _focus.addListener(() => setState(() {}));
    _loadBranches();
    _probeTags();
  }

  void _probeTags() {
    final cap = _menus.space.capabilities['gitTags'];
    if (cap == false) {
      _tagsSupported = false;
      return;
    }
    if (cap == true) _tagsSupported = true;
    final seq = ++_tagSeq;
    gitGetOrNullIfMissing<Map<String, dynamic>>(_menus.space, '${gitBase(_menus.session)}/tags').then(
      (json) {
        if (!mounted || seq != _tagSeq) return;
        if (json == null || json['tags'] is! List) {
          if (_tagsSupported == null) setState(() => _tagsSupported = false);
          return;
        }
        final result = LocalTagsResult.fromJson(json);
        _tagsCache.local = result;
        setState(() => _tagsSupported = true);
      },
      onError: (_) {
        // 僅在伺服器明示 capabilities.gitTags 為 true 時保留入口（供下一層顯示原因並重試）；
        // 未宣告能力且讀取失敗時靜默隱藏，避免對舊版後端誤顯入口。
        if (mounted && seq == _tagSeq && _tagsSupported == null) {
          setState(() => _tagsSupported = false);
        }
      },
    );
  }

  void _openTags() => _levels.push(
    DropLevel(
      title: '标签',
      wide: true,
      builder: (context, levels) => TagListPanel(
        menus: _menus,
        levels: levels,
        status: widget.status,
        sheet: widget.sheet,
        readOnly: widget.readOnly,
        cache: _tagsCache,
        onLocalChanged: (result) {
          if (mounted) setState(() => _tagsCache.local = result);
        },
      ),
    ),
  );

  void _loadBranches() {
    final seq = ++_loadSeq;
    setState(() {
      _error = null;
      _local = null;
    });
    gitGet<Map<String, dynamic>>(_menus.space, '${gitBase(_menus.session)}/branches').then(
      (json) {
        if (!mounted || seq != _loadSeq) return;
        setState(() {
          _local = [
            for (final item in json['local'] as List? ?? const [])
              if (item is Map) LocalBranch(item.cast<String, dynamic>()),
          ];
          _remote = [
            for (final item in json['remote'] as List? ?? const [])
              if (item is Map) RemoteBranch(item.cast<String, dynamic>()),
          ];
        });
      },
      onError: (Object error) {
        if (mounted && seq == _loadSeq) setState(() => _error = '$error');
      },
    );
  }

  void _ensureVisible(int index) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final ctx = _itemKeys[index]?.currentContext;
      if (ctx != null && ctx.mounted) {
        Scrollable.ensureVisible(
          ctx,
          alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
          duration: const Duration(milliseconds: 90),
        );
      }
    });
  }

  @override
  void dispose() {
    _query.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _perform(GitTask task, [DropLevels? levels]) => _menus.attempt(task, levels ?? _levels);

  void _create(DropLevels levels, {String? start, required String from}) =>
      levels.push(_menus.branchForm(start: start, note: '从 $from 创建', placeholder: '例如 feature/search'));

  /// 一個分支的那一層：最後一次提交的說明與時間，下面是它的操作。
  DropLevel _branchLevel(String name, String subject, int at, List<Widget> Function(DropLevels levels) items) =>
      DropLevel(
        title: name,
        builder: (context, levels) {
          final c = TapTheme.colorsOf(context);
          final now = clock.now().millisecondsSinceEpoch;
          return ListenableBuilder(
            listenable: _menus.runner,
            builder: (context, _) => AbsorbPointer(
              absorbing: _menus.runner.busy != null,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    child: Text(
                      '$subject${at > 0 ? ' · ${relativeTime(at * 1000, now)}' : ''}',
                      style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg),
                    ),
                  ),
                  if (_menus.working) _working(),
                  Semantics(
                    label: '$name 的操作',
                    explicitChildNodes: true,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: items(levels),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      );

  Widget _working() => Padding(
    padding: widget.sheet ? const EdgeInsets.only(bottom: 8) : const EdgeInsets.fromLTRB(10, 2, 10, 6),
    child: WorkingNote(agent: _menus.agent),
  );

  List<Widget> _localItems(LocalBranch branch, DropLevels levels) {
    final current = widget.status.branch;
    final into = current ?? 'HEAD';
    final name = branch.name;
    final readOnly = widget.readOnly;
    GitMenuItem item({
      required TapIcon icon,
      required String label,
      String? hint,
      bool disabled = false,
      bool separated = false,
      VoidCallback? onTap,
      Future<void> Function()? run,
    }) => GitMenuItem(
      look: _look,
      icon: icon,
      label: label,
      hint: readOnly ? '仅可查看' : hint,
      disabled: disabled || readOnly,
      separated: separated,
      onTap: onTap,
      run: run,
    );
    if (branch.current) {
      return [
        item(
          icon: TapIcon.arrowDownToLine,
          label: '更新',
          hint: branch.behind > 0
              ? '↓${branch.behind}'
              : branch.upstream != null
              ? '拉取'
              : '无上游',
          run: () => _perform(const GitTask(GitDoing.pull, 'pull'), levels),
        ),
        item(
          icon: TapIcon.arrowUpFromLine,
          label: '推送…',
          hint: branch.ahead > 0 ? '↑${branch.ahead}' : null,
          onTap: () => levels.push(_menus.push(name)),
        ),
        item(
          icon: TapIcon.gitBranchPlus,
          label: '从这里新建分支…',
          onTap: () => _create(levels, start: name, from: name),
        ),
      ];
    }
    return [
      item(
        icon: TapIcon.gitBranch,
        label: '切换到此分支',
        hint: branch.worktree != null ? '在其他工作树' : null,
        disabled: branch.worktree != null,
        run: () => _perform(GitTask(GitDoing.checkout, 'checkout', {'branch': name}), levels),
      ),
      item(
        icon: TapIcon.gitMerge,
        label: '将 $name 合并到 $into',
        onTap: () => _menus.confirm(
          levels,
          GitTask(GitDoing.merge, 'merge', {'branch': name}),
          text: '确定将 $name 合并到当前分支 $into 吗？有冲突时会停下来，可以在「改动」里解决或中止。',
          action: '合并',
          danger: false,
        ),
      ),
      item(
        icon: TapIcon.gitBranch,
        label: '将 $into 变基到 $name',
        disabled: current == null,
        onTap: () => _menus.confirm(
          levels,
          GitTask(GitDoing.rebase, 'rebase', {'onto': name}),
          text: '确定将当前分支 $into 变基到 $name 吗？$into 上的提交会接到 $name 后面重放，hash 会改变。',
          action: '变基',
          danger: false,
        ),
      ),
      item(
        icon: TapIcon.refreshCw,
        label: '更新',
        hint: branch.upstream != null ? (branch.behind > 0 ? '↓${branch.behind}' : '从 ${branch.upstream}') : '无上游',
        disabled: branch.upstream == null,
        run: () => _perform(GitTask(GitDoing.update, 'update', {'name': name}), levels),
      ),
      item(
        icon: TapIcon.arrowUpFromLine,
        label: '推送',
        hint: branch.ahead > 0
            ? '↑${branch.ahead}'
            : branch.upstream != null
            ? null
            : '新分支',
        onTap: () => levels.push(_menus.push(name)),
      ),
      item(
        icon: TapIcon.gitBranchPlus,
        label: '从这里新建分支…',
        onTap: () => _create(levels, start: name, from: name),
      ),
      item(
        icon: TapIcon.trash2,
        label: '删除分支…',
        separated: true,
        onTap: () => _menus.confirm(
          levels,
          GitTask(GitDoing.delete, 'deleteBranch', {'name': name}),
          text: '确定删除分支 $name 吗？此操作不可恢复。',
          action: '删除',
        ),
      ),
    ];
  }

  List<Widget> _remoteItems(RemoteBranch branch, DropLevels levels) {
    final current = widget.status.branch;
    final into = current ?? 'HEAD';
    final name = branch.name;
    final tracked = (_local ?? const <LocalBranch>[]).where((item) => item.name == branch.branch).firstOrNull;
    final readOnly = widget.readOnly;
    return [
      GitMenuItem(
        look: _look,
        icon: TapIcon.gitBranch,
        label: tracked != null ? '切换到 ${branch.branch}' : '签出为本地分支',
        hint: readOnly ? '仅可查看' : (tracked?.current == true ? '当前' : null),
        disabled: readOnly || tracked?.current == true || tracked?.worktree != null,
        run: () => _perform(GitTask(GitDoing.checkout, 'checkout', {'branch': name, 'remote': true}), levels),
      ),
      GitMenuItem(
        look: _look,
        icon: TapIcon.gitMerge,
        label: '将 $name 合并到 $into',
        hint: readOnly ? '仅可查看' : null,
        disabled: readOnly,
        onTap: () => _menus.confirm(
          levels,
          GitTask(GitDoing.merge, 'merge', {'branch': name, 'remote': true}),
          text: '确定将 $name 合并到当前分支 $into 吗？',
          action: '合并',
          danger: false,
        ),
      ),
      GitMenuItem(
        look: _look,
        icon: TapIcon.gitBranch,
        label: '将 $into 变基到 $name',
        hint: readOnly ? '仅可查看' : null,
        disabled: readOnly || current == null,
        onTap: () => _menus.confirm(
          levels,
          GitTask(GitDoing.rebase, 'rebase', {'onto': name, 'remote': true}),
          text: '确定将当前分支 $into 变基到 $name 吗？',
          action: '变基',
          danger: false,
        ),
      ),
      GitMenuItem(
        look: _look,
        icon: TapIcon.gitBranchPlus,
        label: '从这里新建分支…',
        hint: readOnly ? '仅可查看' : null,
        disabled: readOnly,
        onTap: () => _create(levels, start: name, from: name),
      ),
      GitMenuItem(
        look: _look,
        icon: TapIcon.trash2,
        label: '删除远程分支…',
        hint: readOnly ? '仅可查看' : null,
        disabled: readOnly,
        separated: true,
        onTap: () => _menus.confirm(
          levels,
          GitTask(GitDoing.delete, 'deleteBranch', {'name': name, 'remote': true}),
          text: '确定删除远程分支 $name 吗？这会从远程仓库移除这个分支，且不可恢复。',
          action: '删除',
        ),
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final sheet = widget.sheet;
    final readOnly = widget.readOnly;
    final touch = UiScale.touchOf(context);
    final status = widget.status;
    final current = status.branch;
    final words = _query.text.trim().toLowerCase();
    bool match(String text) => words.isEmpty || text.toLowerCase().contains(words);
    final changed = status.files.length;
    // 推送排在最前面、右邊沒有「›」（網頁端 BranchMenu.tsx 的 rootActions；狀態列與右側欄的「Git」共用這一份）。
    final actions = <({String label, bool enabled, VoidCallback run, Widget row})>[
      (
        label: '推送…',
        enabled: !readOnly && current != null,
        run: () => _levels.push(_menus.push()),
        row: GitMenuItem(
          look: _look,
          icon: TapIcon.arrowUpFromLine,
          label: '推送…',
          hint: readOnly ? '仅可查看' : (status.ahead > 0 ? '↑${status.ahead}' : null),
          disabled: readOnly || current == null,
          onTap: () => _levels.push(_menus.push()),
        ),
      ),
      (
        label: '更新代码',
        enabled: !readOnly,
        run: () => _perform(const GitTask(GitDoing.pull, 'pull')),
        row: GitMenuItem(
          look: _look,
          icon: TapIcon.arrowDownToLine,
          label: '更新代码',
          hint: readOnly ? '仅可查看' : (status.behind > 0 ? '↓${status.behind}' : null),
          disabled: readOnly,
          run: () => _perform(const GitTask(GitDoing.pull, 'pull')),
        ),
      ),
      (
        label: '提取远程分支',
        enabled: !readOnly,
        run: () => _perform(const GitTask(GitDoing.fetch, 'fetch')),
        row: GitMenuItem(
          look: _look,
          icon: TapIcon.cloudDownload,
          label: '提取远程分支',
          hint: readOnly ? '仅可查看' : null,
          disabled: readOnly,
          run: () => _perform(const GitTask(GitDoing.fetch, 'fetch')),
        ),
      ),
      (
        label: '提交代码…',
        enabled: !readOnly,
        run: () => _levels.choose(() => _menus.onChanges(compose: true)),
        row: GitMenuItem(
          look: _look,
          icon: TapIcon.circleCheck,
          label: '提交代码…',
          hint: readOnly ? '仅可查看' : (changed > 0 ? '$changed${status.truncated ? '+' : ''} 个改动' : null),
          disabled: readOnly,
          onTap: () => _levels.choose(() => _menus.onChanges(compose: true)),
        ),
      ),
      (
        label: '新建分支…',
        enabled: !readOnly,
        run: () => _create(_levels, from: current ?? 'HEAD'),
        row: GitMenuItem(
          look: _look,
          icon: TapIcon.gitBranchPlus,
          label: '新建分支…',
          hint: readOnly ? '仅可查看' : null,
          disabled: readOnly,
          onTap: () => _create(_levels, from: current ?? 'HEAD'),
        ),
      ),
      if (_menus.space.capabilities['prManage'] == true && _menus.onOpenPullRequest != null)
        (
          label: 'Pull Request…',
          enabled: true,
          run: () => _levels.choose(_menus.onOpenPullRequest!),
          row: GitMenuItem(
            look: _look,
            icon: TapIcon.gitPullRequest,
            label: 'Pull Request…',
            onTap: () => _levels.choose(_menus.onOpenPullRequest!),
          ),
        ),
      if (_tagsSupported == true)
        (
          label: '标签',
          enabled: true,
          run: _openTags,
          row: GitMenuItem(
            look: _look,
            icon: TapIcon.tag,
            label: '标签',
            hint: switch (_tagsCache.local?.tags.length) {
              final count? when count > 0 => '$count',
              _ => null,
            },
            chevron: true,
            onTap: _openTags,
          ),
        ),
    ];
    final shownActions = [
      for (final action in actions)
        if (match(action.label)) action,
    ];
    final local = _local ?? const <LocalBranch>[];
    final localShown = [
      for (final branch in local)
        if (match(branch.name)) branch,
    ];
    final remoteShown = [
      for (final branch in _remote)
        if (match(branch.name)) branch,
    ];
    final visibleLocal = words.isEmpty ? localShown.take(_listLimit).toList() : localShown;
    final visibleRemote = words.isEmpty ? remoteShown.take(_listLimit).toList() : remoteShown;

    // 鍵盤導覽索引清單：與實際可見列一一對應。
    final navTargets = <({bool enabled, VoidCallback run})>[
      for (final action in shownActions) (enabled: action.enabled, run: action.run),
      if (_error == null && _local != null) ...[
        for (final branch in visibleLocal)
          (
            enabled: true,
            run: () => _levels.push(
              _branchLevel(branch.name, branch.subject, branch.at, (levels) => _localItems(branch, levels)),
            ),
          ),
        for (final branch in visibleRemote)
          (
            enabled: true,
            run: () => _levels.push(
              _branchLevel(branch.name, branch.subject, branch.at, (levels) => _remoteItems(branch, levels)),
            ),
          ),
      ],
    ];
    final navCount = navTargets.length;
    final activeIndex = navCount == 0 ? -1 : _picked.clamp(0, navCount - 1);
    final selectedFill = mix(c.brand, theme.dark ? 0.16 : 0.09, c.panelBg, space: MixSpace.oklab);
    GlobalKey keyFor(int index) => _itemKeys.putIfAbsent(index, GlobalKey.new);

    void moveSelection(int delta) {
      if (navCount == 0) return;
      var next = activeIndex < 0 ? 0 : activeIndex;
      for (var step = 0; step < navCount; step++) {
        next = (next + delta) % navCount;
        if (next < 0) next += navCount;
        if (navTargets[next].enabled) {
          setState(() => _picked = next);
          _ensureVisible(next);
          return;
        }
      }
    }

    KeyEventResult handleSearchKey(FocusNode node, KeyEvent event) {
      if (event is! KeyDownEvent && event is! KeyRepeatEvent) return KeyEventResult.ignored;
      final composing = _query.value.composing;
      if (composing.isValid && !composing.isCollapsed) return KeyEventResult.ignored;
      if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
        moveSelection(1);
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
        moveSelection(-1);
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.enter || event.logicalKey == LogicalKeyboardKey.numpadEnter) {
        if (activeIndex >= 0 && activeIndex < navCount && navTargets[activeIndex].enabled) {
          navTargets[activeIndex].run();
          return KeyEventResult.handled;
        }
      }
      return KeyEventResult.ignored;
    }

    final now = clock.now().millisecondsSinceEpoch;
    Widget heading(String text) => Padding(
      padding: EdgeInsets.fromLTRB(9, sheet ? 10 : 8, 9, 4),
      child: Text(
        text,
        style: TapText.sans(10.3, height: 15, weight: FontWeight.w600, color: c.mutedFg),
      ),
    );
    final focused = _focus.hasFocus;
    final search = Semantics(
      label: '搜索分支和操作',
      textField: true,
      child: Focus(
        onKeyEvent: handleSearchKey,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _focus.requestFocus,
          child: AnimatedContainer(
            duration: TapMotion.fast,
            height: sheet ? 36 : 30 * 13 / 14,
            margin: sheet ? const EdgeInsets.only(bottom: 6) : const EdgeInsets.fromLTRB(3, 3, 3, 5),
            padding: const EdgeInsets.symmetric(horizontal: 9),
            decoration: BoxDecoration(
              color: c.bg,
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * 0.9),
              border: Border.all(color: focused ? c.brand.withValues(alpha: 0.45) : c.border),
              boxShadow: [if (focused) BoxShadow(color: c.brand.withValues(alpha: 0.12), spreadRadius: 3)],
            ),
            child: Row(
              children: [
                TapIconView(TapIcon.search, size: 14, color: c.mutedFg),
                const SizedBox(width: 6),
                Expanded(
                  child: CupertinoTextField(
                    cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                    controller: _query,
                    focusNode: _focus,
                    // 電腦上直接打字；觸控時不自己叫出鍵盤（蓋住半個畫面）。
                    autofocus: !touch,
                    decoration: null,
                    padding: EdgeInsets.zero,
                    style: TapText.sans(12, height: 18, color: c.fg),
                    placeholder: '搜索分支和操作',
                    placeholderStyle: TapText.sans(12, height: 18, color: c.mutedFg),
                    cursorColor: c.brand,
                    autocorrect: false,
                    enableSuggestions: platformEnableSuggestions(),
                    textCapitalization: TextCapitalization.none,
                    textInputAction: TextInputAction.go,
                    onSubmitted: (_) {
                      if (activeIndex >= 0 && activeIndex < navCount && navTargets[activeIndex].enabled) {
                        navTargets[activeIndex].run();
                      }
                    },
                  ),
                ),
                if (_query.text.isNotEmpty)
                  Semantics(
                    button: true,
                    label: '清除搜索',
                    excludeSemantics: true,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => _query.clear(),
                      child: Padding(
                        padding: const EdgeInsets.only(left: 4),
                        child: TapIconView(TapIcon.x, size: 14, color: c.mutedFg),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    var navIndex = 0;
    final list = <Widget>[
      for (final action in shownActions)
        () {
          final index = navIndex++;
          final selected = !touch && index == activeIndex && action.enabled;
          return Container(
            key: keyFor(index),
            decoration: selected
                ? BoxDecoration(color: selectedFill, borderRadius: BorderRadius.circular(TapSizes.radiusSm * 0.82))
                : null,
            child: action.row,
          );
        }(),
      if (_error != null)
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 8,
            children: [
              Text('无法读取分支：$_error', style: TapText.sans(11.6, height: 17.2, color: c.mutedFg)),
              TapButton(label: '重试', icon: TapIcon.refreshCw, small: true, onPressed: _loadBranches),
            ],
          ),
        )
      else if (_local == null)
        const GitMenuEmpty('正在读取分支…')
      else ...[
        heading('本地分支（${localShown.length}）'),
        for (final branch in visibleLocal)
          () {
            final index = navIndex++;
            return _BranchRow(
              key: keyFor(index),
              name: branch.name,
              sheet: sheet,
              selected: !touch && index == activeIndex,
              current: branch.current,
              elsewhere: branch.worktree != null,
              ahead: branch.ahead,
              behind: branch.behind,
              when: branch.at > 0 ? relativeTime(branch.at * 1000, now) : '',
              onOpen: () => _levels.push(
                _branchLevel(branch.name, branch.subject, branch.at, (levels) => _localItems(branch, levels)),
              ),
            );
          }(),
        if (localShown.isEmpty) const GitMenuEmpty('无本地分支'),
        heading('远程分支（${remoteShown.length}）'),
        for (final branch in visibleRemote)
          () {
            final index = navIndex++;
            return _BranchRow(
              key: keyFor(index),
              name: branch.name,
              sheet: sheet,
              selected: !touch && index == activeIndex,
              when: branch.at > 0 ? relativeTime(branch.at * 1000, now) : '',
              onOpen: () => _levels.push(
                _branchLevel(branch.name, branch.subject, branch.at, (levels) => _remoteItems(branch, levels)),
              ),
            );
          }(),
        if (remoteShown.isEmpty) const GitMenuEmpty('无远程分支'),
        if (words.isEmpty && (localShown.length > _listLimit || remoteShown.length > _listLimit))
          const GitMenuEmpty('分支较多，仅列出最近的；可通过搜索查找其余分支。'),
        if (words.isNotEmpty && shownActions.isEmpty && localShown.isEmpty && remoteShown.isEmpty)
          const GitMenuEmpty('无匹配项'),
      ],
    ];
    final top = <Widget>[
      search,
      if (readOnly)
        Container(
          margin: sheet ? const EdgeInsets.only(bottom: 8) : const EdgeInsets.fromLTRB(4, 0, 4, 6),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm)),
          child: Text('当前设备仅可查看分支，切换或提交操作需先取得输入权。', style: TapText.sans(11.1, height: 16.5, color: c.mutedFg)),
        ),
      if (_menus.working) _working(),
      if (status.operation != null)
        Semantics(
          container: true,
          button: true,
          label: '${operationText(status)}，去处理',
          onTap: () => _levels.choose(() => _menus.onChanges()),
          excludeSemantics: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => _levels.choose(() => _menus.onChanges()),
            child: Container(
              margin: sheet ? const EdgeInsets.only(bottom: 8) : const EdgeInsets.fromLTRB(4, 2, 4, 6),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              decoration: BoxDecoration(
                color: mix(c.destructive, 0.08, const Color(0x00000000)),
                borderRadius: BorderRadius.circular(TapSizes.radiusSm),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      operationText(status),
                      style: TapText.sans(11.6071, height: 17.4107, color: c.destructive),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '去处理',
                    style: TapText.sans(
                      11.1429,
                      height: 16.7143,
                      color: c.destructive,
                    ).copyWith(decoration: TextDecoration.underline, decorationColor: c.destructive),
                  ),
                ],
              ),
            ),
          ),
        ),
    ];
    final menu = ListenableBuilder(
      listenable: _menus.runner,
      builder: (context, _) => AbsorbPointer(
        absorbing: _menus.runner.busy != null,
        child: Semantics(
          label: '分支和操作',
          explicitChildNodes: true,
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: list),
        ),
      ),
    );
    // 手機的一頁：搜尋框在上面不動，清單在下面捲；電腦的浮層整個捲（DropMenu 管）。
    if (sheet) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ...top,
          Expanded(
            child: SingleChildScrollView(
              padding: EdgeInsets.only(bottom: MediaQuery.viewPaddingOf(context).bottom + 16),
              child: menu,
            ),
          ),
        ],
      );
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [...top, menu],
    );
  }
}

/// 分支的一列（`.git-branch-row`）：圖示、等寬的名稱（目前的加粗）、「当前」「其他工作树」的小標、領先落後或最後提交的時間、
/// 右邊一個箭頭。
class _BranchRow extends StatefulWidget {
  const _BranchRow({
    super.key,
    required this.name,
    required this.sheet,
    required this.when,
    required this.onOpen,
    this.selected = false,
    this.current = false,
    this.elsewhere = false,
    this.ahead = 0,
    this.behind = 0,
  });

  final String name;
  final bool sheet;
  final bool selected;
  final bool current;
  final bool elsewhere;
  final int ahead;
  final int behind;
  final String when;
  final VoidCallback onOpen;

  @override
  State<_BranchRow> createState() => _BranchRowState();
}

class _BranchRowState extends State<_BranchRow> {
  var _down = false;
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final touch = UiScale.touchOf(context);
    final lit = _down || (!touch && _over) || widget.selected;
    final bg = widget.selected
        ? mix(c.brand, theme.dark ? 0.16 : 0.09, c.panelBg, space: MixSpace.oklab)
        : (lit ? c.muted : null);
    final size = widget.sheet ? 12.5357 : 11.6071;
    final meta = TapText.sans(10.6786, height: 10.6786, color: c.mutedFg);
    Widget tag(String text, {bool muted = false}) => Container(
      height: 18,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: muted ? c.muted : c.brandSoft,
        borderRadius: BorderRadius.circular(TapSizes.radiusPill),
      ),
      child: Text(text, style: TapText.sans(10.2143, height: 14, color: muted ? c.mutedFg : c.brand)),
    );
    return Semantics(
      container: true,
      button: true,
      label: [
        widget.name,
        if (widget.current) '当前',
        if (widget.elsewhere) '其他工作树',
        if (widget.ahead > 0) '↑${widget.ahead}',
        if (widget.behind > 0) '↓${widget.behind}',
        if (widget.ahead == 0 && widget.behind == 0 && widget.when.isNotEmpty) widget.when,
      ].join(' '),
      onTap: widget.onOpen,
      excludeSemantics: true,
      child: MouseRegion(
        onEnter: (_) => setState(() => _over = true),
        onExit: (_) => setState(() => _over = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (_) => setState(() => _down = true),
          onTapCancel: () => setState(() => _down = false),
          onTapUp: (_) => setState(() => _down = false),
          onTap: widget.onOpen,
          child: Container(
            constraints: BoxConstraints(minHeight: widget.sheet ? 42 : (touch ? 33 : 30 * desktopPx)),
            padding: const EdgeInsets.symmetric(horizontal: 9),
            decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(TapSizes.radiusSm * 0.82)),
            child: Row(
              children: [
                TapIconView(TapIcon.gitBranch, size: 14, color: c.mutedFg),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    widget.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.mono(
                      size,
                      height: size * 1.5,
                      weight: widget.current ? FontWeight.w600 : FontWeight.w400,
                      color: widget.current || lit ? c.fg : c.fg2,
                    ),
                  ),
                ),
                if (widget.current) ...[const SizedBox(width: 10), tag('当前')],
                if (widget.elsewhere) ...[const SizedBox(width: 10), tag('其他工作树', muted: true)],
                const SizedBox(width: 10),
                if (widget.ahead > 0)
                  Text(
                    '↑${widget.ahead}',
                    style: meta.copyWith(color: c.fg2, fontWeight: tapWeight(FontWeight.w500)),
                  ),
                if (widget.behind > 0) ...[
                  if (widget.ahead > 0) const SizedBox(width: 4),
                  Text(
                    '↓${widget.behind}',
                    style: meta.copyWith(color: c.fg2, fontWeight: tapWeight(FontWeight.w500)),
                  ),
                ],
                if (widget.ahead == 0 && widget.behind == 0 && widget.when.isNotEmpty) Text(widget.when, style: meta),
                const SizedBox(width: 10),
                Opacity(opacity: 0.6, child: TapIconView(TapIcon.chevronRight, size: 14, color: c.mutedFg)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
