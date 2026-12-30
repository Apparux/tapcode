// Git 標籤清單、單一標籤操作與新建標籤表單（由分支選單的「标签」與提交選單的「新建标签…」進入）。
// - 先立即列出本機標籤，遠端狀態讀到後再標示「未推送」「仅在远程」「与远程不一致」（已推送不加標示）。
// - 讀不到遠端時顯示原因與「重试」，本機清單照常可用。
// - 清單使用 ListView.builder，數千個標籤仍保持流暢。
// - 新建標籤支援「同时推送到 <远程>」（記憶上次選擇、無遠端或舊版後端隱藏）；建立成功但推送失敗時留在表單並提供「再次推送」。
import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../logic/format.dart' show relativeTime;
import '../../logic/git.dart';
import '../../logic/git_errors.dart';
import '../../logic/git_tags.dart';
import '../../platform/text_input.dart';
import '../../state/git_runner.dart';
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart' show Spinner, TapButton, mix;
import '../../ui/cursor_blink.dart';
import '../../ui/drop_menu.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/git_notice.dart';
import '../../ui/icon.dart';
import '../../ui/ui_scale.dart';
import 'commit_box.dart' show GitCheck, GitErrorView, WorkingNote;
import 'git_menus.dart';

/// 在同一次分支選單開啟期間快取本機與遠端標籤，避免點入標籤動作後按返回時重新讀取閃動。
class GitTagsCache {
  LocalTagsResult? local;
  String? remoteName;
  List<RemoteTag>? remoteTags;
  Object? remoteError;

  void invalidate() {
    local = null;
    remoteTags = null;
    remoteError = null;
  }
}

/// 標籤清單那一層（電腦為 DropMenu 寬浮層，手機為推入的 LevelsPage 下一層）。
class TagListPanel extends StatefulWidget {
  const TagListPanel({
    super.key,
    required this.menus,
    required this.levels,
    required this.status,
    required this.sheet,
    this.readOnly = false,
    this.cache,
    this.onLocalChanged,
  });

  final GitMenus menus;
  final DropLevels levels;
  final GitStatus status;
  final bool sheet;
  final bool readOnly;
  final GitTagsCache? cache;
  final ValueChanged<LocalTagsResult>? onLocalChanged;

  @override
  State<TagListPanel> createState() => _TagListPanelState();
}

class _TagListPanelState extends State<TagListPanel> {
  final _query = TextEditingController();
  final _focus = FocusNode();

  LocalTagsResult? _local;
  Object? _localError;
  var _localSeq = 0;

  String? _remoteName;
  List<RemoteTag>? _remoteTags;
  Object? _remoteError;
  var _remoteLoading = false;
  var _remoteSeq = 0;

  List<TagEntry> _merged = const [];
  List<TagEntry> _filtered = const [];

  GitMenus get _menus => widget.menus;
  DropLevels get _levels => widget.levels;
  GitItemLook get _look => _menus.look;

  @override
  void initState() {
    super.initState();
    _query.addListener(_onQueryChanged);
    _focus.addListener(() {
      if (mounted) setState(() {});
    });
    final cache = widget.cache;
    if (cache?.local != null) {
      _local = cache!.local;
      _remoteName = _pickRemote(_local!, cache.remoteName);
      _remoteTags = cache.remoteName == _remoteName ? cache.remoteTags : null;
      _remoteError = cache.remoteName == _remoteName ? cache.remoteError : null;
      _recompute();
      if (_remoteName != null && _remoteTags == null && _remoteError == null) {
        _loadRemote(_remoteName!);
      }
    } else {
      _loadLocal();
    }
  }

  @override
  void dispose() {
    _query.dispose();
    _focus.dispose();
    super.dispose();
  }

  String? _pickRemote(LocalTagsResult local, String? preferred) {
    if (preferred != null && local.remotes.contains(preferred)) return preferred;
    return local.preferredRemote;
  }

  void _onQueryChanged() {
    setState(() {
      _filtered = filterTags(_merged, _query.text);
    });
  }

  void _recompute() {
    final local = _local;
    if (local == null) {
      _merged = const [];
      _filtered = const [];
      return;
    }
    _merged = mergeTags(local.tags, _remoteTags);
    _filtered = filterTags(_merged, _query.text);
  }

  void _loadLocal() {
    final seq = ++_localSeq;
    setState(() {
      _local = null;
      _localError = null;
      _remoteTags = null;
      _remoteError = null;
      _remoteLoading = false;
      _merged = const [];
      _filtered = const [];
    });
    gitGet<Map<String, dynamic>>(_menus.space, '${gitBase(_menus.session)}/tags').then(
      (json) {
        if (!mounted || seq != _localSeq) return;
        final result = LocalTagsResult.fromJson(json);
        final remote = _pickRemote(result, _remoteName ?? widget.cache?.remoteName);
        widget.cache
          ?..local = result
          ..remoteName = remote
          ..remoteTags = null
          ..remoteError = null;
        widget.onLocalChanged?.call(result);
        setState(() {
          _local = result;
          _remoteName = remote;
          _recompute();
        });
        if (remote != null) _loadRemote(remote);
      },
      onError: (Object error) {
        if (!mounted || seq != _localSeq) return;
        setState(() => _localError = error);
      },
    );
  }

  void _loadRemote(String remote) {
    final seq = ++_remoteSeq;
    setState(() {
      _remoteLoading = true;
      _remoteError = null;
      _remoteTags = null;
      _recompute();
    });
    final path = '${gitBase(_menus.session)}/tags/remote?remote=${Uri.encodeQueryComponent(remote)}';
    gitGet<Map<String, dynamic>>(_menus.space, path).then(
      (json) {
        if (!mounted || seq != _remoteSeq) return;
        final result = RemoteTagsResult.fromJson(json);
        widget.cache
          ?..remoteName = remote
          ..remoteTags = result.tags
          ..remoteError = null;
        setState(() {
          _remoteLoading = false;
          _remoteTags = result.tags;
          _remoteError = null;
          _recompute();
        });
      },
      onError: (Object error) {
        if (!mounted || seq != _remoteSeq) return;
        widget.cache
          ?..remoteName = remote
          ..remoteTags = null
          ..remoteError = error;
        setState(() {
          _remoteLoading = false;
          _remoteTags = null;
          _remoteError = error;
          _recompute();
        });
      },
    );
  }

  void _selectRemote(String remote) {
    if (remote == _remoteName) return;
    widget.cache
      ?..remoteName = remote
      ..remoteTags = null
      ..remoteError = null;
    setState(() {
      _remoteName = remote;
      _remoteTags = null;
      _remoteError = null;
      _recompute();
    });
    _loadRemote(remote);
  }

  void _openCreateTag() {
    final head = widget.status.head;
    final local = _local;
    if (head == null || widget.readOnly) return;
    _levels.push(
      _menus.tagForm(
        head,
        remotes: local?.remotes,
        defaultRemote: _remoteName ?? local?.preferredRemote,
        popOnDone: true,
        onCreated: () {
          widget.cache?.invalidate();
        },
      ),
    );
  }

  DropLevel _tagActionsLevel(TagEntry entry) {
    final remoteName = _remoteName;
    final hasRemote = (_local?.remotes.isNotEmpty ?? false) && remoteName != null;
    final readOnly = widget.readOnly;
    final badge = tagSyncBadge(entry.state);
    return DropLevel(
      title: entry.name,
      builder: (context, levels) {
        final c = TapTheme.colorsOf(context);
        final now = clock.now().millisecondsSinceEpoch;
        final leadLines = <String>[];
        if (entry.state == TagSyncState.diverged && entry.local != null && entry.remoteHash != null) {
          leadLines.add('本地 ${shortHash(entry.local!.hash)} · 远程 $remoteName ${shortHash(entry.remoteHash!)}');
        } else if (entry.hash.isNotEmpty) {
          final pieces = <String>[
            shortHash(entry.hash),
            if (!entry.commit) '非提交对象' else if (entry.subject.isNotEmpty) entry.subject,
            if (entry.at > 0) relativeTime(entry.at * 1000, now),
          ];
          leadLines.add(pieces.join(' · '));
        }
        final fullMessage = entry.message?.trim();
        if (fullMessage != null && fullMessage.isNotEmpty && fullMessage != entry.subject) {
          leadLines.add(fullMessage);
        }

        final canPush =
            !readOnly &&
            hasRemote &&
            entry.local != null &&
            (entry.state == TagSyncState.unpushed || entry.state == TagSyncState.unknown);
        final pushHint = readOnly
            ? '仅可查看'
            : !hasRemote
            ? '无远程仓库'
            : switch (entry.state) {
                TagSyncState.synced => '已同步',
                TagSyncState.diverged => '与远程不一致',
                _ => null,
              };
        final pushNote = entry.state == TagSyncState.diverged ? '远程已存在同名标签且指向不同提交，不支持强制覆盖。' : null;

        final isRemoteOnly = entry.state == TagSyncState.remoteOnly;
        final canCheckout = !readOnly && !isRemoteOnly && entry.commit && entry.hash.isNotEmpty;
        final canInspect = _menus.onCommit != null;
        final inspectEnabled = !isRemoteOnly && entry.commit && entry.hash.isNotEmpty;

        return ListenableBuilder(
          listenable: _menus.runner,
          builder: (context, _) => AbsorbPointer(
            absorbing: _menus.runner.busy != null,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (leadLines.isNotEmpty || badge != null)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 4,
                      children: [
                        if (badge != null) _TagBadge(state: entry.state, text: badge),
                        for (final line in leadLines)
                          Text(
                            line,
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                            style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg),
                          ),
                      ],
                    ),
                  ),
                if (_menus.working)
                  Padding(
                    padding: widget.sheet ? const EdgeInsets.only(bottom: 8) : const EdgeInsets.fromLTRB(10, 2, 10, 6),
                    child: WorkingNote(agent: _menus.agent),
                  ),
                Semantics(
                  label: '${entry.name} 的操作',
                  explicitChildNodes: true,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (entry.local != null)
                        GitMenuItem(
                          look: _look,
                          icon: TapIcon.arrowUpFromLine,
                          label: hasRemote ? '推送到 $remoteName' : '推送',
                          hint: pushHint,
                          note: pushNote,
                          disabled: !canPush,
                          run: () => _menus.attempt(
                            GitTask(GitDoing.pushTag, 'pushTag', {'name': entry.name, 'remote': ?remoteName}),
                            levels,
                          ),
                        ),
                      GitMenuItem(
                        look: _look,
                        icon: TapIcon.gitCommitHorizontal,
                        label: '签出…',
                        hint: readOnly
                            ? '仅可查看'
                            : isRemoteOnly
                            ? '请先获取'
                            : (!entry.commit ? '非提交对象' : null),
                        disabled: !canCheckout,
                        onTap: () => _menus.confirm(
                          levels,
                          GitTask(GitDoing.detach, 'detach', {'hash': entry.hash}),
                          text: tagCheckoutConfirmText(entry.name, entry.hash),
                          action: '签出',
                          danger: false,
                        ),
                      ),
                      GitMenuItem(
                        look: _look,
                        icon: TapIcon.copy,
                        label: '复制名称',
                        hint: entry.name,
                        onTap: () => levels.choose(() async {
                          await Clipboard.setData(ClipboardData(text: entry.name));
                          final host = _menus.context();
                          if (host.mounted) showGitNotice(host, '已复制 ${entry.name}');
                        }),
                      ),
                      if (canInspect)
                        GitMenuItem(
                          look: _look,
                          icon: TapIcon.history,
                          label: '在提交记录中查看',
                          hint: isRemoteOnly ? '请先获取' : (!entry.commit ? '非提交对象' : null),
                          disabled: !inspectEnabled,
                          onTap: () => levels.choose(() => _menus.onCommit!(entry.hash)),
                        ),
                      if (entry.local != null)
                        GitMenuItem(
                          look: _look,
                          icon: TapIcon.trash2,
                          label: '删除本地标签…',
                          hint: readOnly ? '仅可查看' : null,
                          disabled: readOnly,
                          separated: true,
                          danger: true,
                          onTap: () => _menus.confirm(
                            levels,
                            GitTask(GitDoing.deleteTag, 'deleteTag', {
                              'name': entry.name,
                              'scope': 'local',
                              'expectedHash': entry.local!.hash,
                            }),
                            text: tagDeleteLocalConfirmText(entry.name, entry.local!.hash),
                            action: '删除本地标签',
                          ),
                        ),
                      if (hasRemote && entry.remoteHash != null)
                        GitMenuItem(
                          look: _look,
                          icon: TapIcon.trash2,
                          label: '删除远程标签…',
                          hint: readOnly ? '仅可查看' : remoteName,
                          disabled: readOnly,
                          separated: entry.local == null,
                          danger: true,
                          onTap: () => _menus.confirm(
                            levels,
                            GitTask(GitDoing.deleteTag, 'deleteTag', {
                              'name': entry.name,
                              'scope': 'remote',
                              'remote': remoteName,
                              'expectedHash': entry.remoteHash!,
                            }),
                            text: tagDeleteRemoteConfirmText(entry.name, remoteName, entry.remoteHash!),
                            action: '删除远程标签',
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  String _remoteErrorMessage(Object error) {
    if (error is GitError) {
      final advice = adviceFor(error.kind, error.message, GitDoing.fetch);
      return advice.title;
    }
    return '$error';
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final sheet = widget.sheet;
    final touch = UiScale.touchOf(context);
    final k = cssPx(context);
    final focused = _focus.hasFocus;
    final local = _local;
    final remotes = local?.remotes ?? const <String>[];
    final canCreate = !widget.readOnly && widget.status.head != null && local != null;

    final search = Semantics(
      label: '搜索标签',
      textField: true,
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
                  autofocus: !touch,
                  decoration: null,
                  padding: EdgeInsets.zero,
                  style: TapText.sans(12, height: 18, color: c.fg),
                  placeholder: '搜索标签',
                  placeholderStyle: TapText.sans(12, height: 18, color: c.mutedFg),
                  cursorColor: c.brand,
                  autocorrect: false,
                  enableSuggestions: platformEnableSuggestions(),
                  textCapitalization: TextCapitalization.none,
                  textInputAction: TextInputAction.search,
                ),
              ),
              if (_query.text.isNotEmpty)
                Semantics(
                  button: true,
                  label: '清除搜索',
                  excludeSemantics: true,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: _query.clear,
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
    );

    final top = <Widget>[
      search,
      if (widget.readOnly)
        Container(
          margin: sheet ? const EdgeInsets.only(bottom: 6) : const EdgeInsets.fromLTRB(4, 0, 4, 5),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm)),
          child: Text('当前设备仅可查看标签，推送、签出或删除操作需先取得输入权。', style: TapText.sans(11.1, height: 16.5, color: c.mutedFg)),
        ),
      if (remotes.length > 1 && _remoteName != null)
        Padding(
          padding: sheet ? const EdgeInsets.only(bottom: 6) : EdgeInsets.fromLTRB(4 * k, 0, 4 * k, 5 * k),
          child: Align(
            alignment: Alignment.centerLeft,
            child: GitSegment<String>(
              label: '比对哪个远程的标签',
              items: [for (final name in remotes) (name, name)],
              value: _remoteName!,
              onChanged: _selectRemote,
            ),
          ),
        ),
      if (canCreate)
        GitMenuItem(
          look: _look,
          icon: TapIcon.plus,
          label: '新建标签…',
          hint: shortHash(widget.status.head!),
          chevron: true,
          onTap: _openCreateTag,
        ),
      if (_remoteLoading && _remoteName != null)
        Padding(
          padding: sheet ? const EdgeInsets.fromLTRB(4, 4, 4, 6) : EdgeInsets.fromLTRB(9 * k, 4 * k, 9 * k, 5 * k),
          child: Row(
            spacing: 6,
            children: [
              Spinner(size: 11, color: c.mutedFg),
              Expanded(
                child: Text(
                  '正在获取远程 $_remoteName 的标签状态…',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(10.6786, height: 15.5, color: c.mutedFg),
                ),
              ),
            ],
          ),
        )
      else if (_remoteError != null && _remoteName != null)
        Container(
          margin: sheet ? const EdgeInsets.only(top: 4, bottom: 6) : EdgeInsets.fromLTRB(4 * k, 3 * k, 4 * k, 5 * k),
          padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 7 * k),
          decoration: BoxDecoration(
            color: c.muted,
            borderRadius: BorderRadius.circular(TapSizes.radiusSm),
            border: Border.all(color: c.border, width: k),
          ),
          child: Row(
            spacing: 8,
            children: [
              Expanded(
                child: Text(
                  '无法获取远程 $_remoteName 的标签状态：${_remoteErrorMessage(_remoteError!)}',
                  style: TapText.sans(11.1, height: 16, color: c.mutedFg),
                ),
              ),
              TapButton(label: '重试', icon: TapIcon.refreshCw, small: true, onPressed: () => _loadRemote(_remoteName!)),
            ],
          ),
        ),
    ];

    Widget body;
    if (_localError != null) {
      body = Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 8,
          children: [
            Text('无法读取标签：$_localError', style: TapText.sans(11.6, height: 17.2, color: c.mutedFg)),
            TapButton(label: '重试', icon: TapIcon.refreshCw, small: true, onPressed: _loadLocal),
          ],
        ),
      );
    } else if (local == null) {
      body = const GitMenuEmpty('正在读取标签…');
    } else if (_filtered.isEmpty) {
      body = GitMenuEmpty(_query.text.trim().isEmpty ? '暂无标签' : '无匹配标签');
    } else {
      final now = clock.now().millisecondsSinceEpoch;
      final listView = ListView.builder(
        padding: sheet
            ? EdgeInsets.only(top: 2, bottom: MediaQuery.viewPaddingOf(context).bottom + 16)
            : EdgeInsets.only(top: 2 * k, bottom: 6 * k),
        itemCount: _filtered.length,
        itemBuilder: (context, index) {
          final entry = _filtered[index];
          return _TagRow(
            entry: entry,
            sheet: sheet,
            when: entry.at > 0 ? relativeTime(entry.at * 1000, now) : '',
            onOpen: () => _levels.push(_tagActionsLevel(entry)),
          );
        },
      );
      if (sheet) {
        body = Expanded(child: listView);
      } else {
        // 電腦浮層在標籤少時緊湊顯示，標籤多時在浮層最大高度內流暢捲動。
        final scale = MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 2.0);
        final estimated = _filtered.length * (54.0 * k * scale) + 12 * k;
        body = Flexible(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: math.min(340 * k, estimated)),
            child: listView,
          ),
        );
      }
    }

    return Semantics(
      label: '标签列表',
      explicitChildNodes: true,
      child: Column(
        mainAxisSize: sheet ? MainAxisSize.max : MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [...top, body],
      ),
    );
  }
}

class _TagBadge extends StatelessWidget {
  const _TagBadge({required this.state, required this.text});

  final TagSyncState state;
  final String text;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final (bg, fg) = switch (state) {
      TagSyncState.unpushed => (c.brandSoft, c.brand),
      TagSyncState.remoteOnly => (c.muted, c.mutedFg),
      TagSyncState.diverged => (mix(c.destructive, 0.12, c.panelBg, space: MixSpace.oklab), c.destructive),
      TagSyncState.synced || TagSyncState.unknown => (c.muted, c.mutedFg),
    };
    return Container(
      height: 18,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
      // 寬度貼合文字：用 Container 的 alignment 會在操作頁撐滿整行。
      child: Center(
        widthFactor: 1,
        child: Text(text, style: TapText.sans(10.2143, height: 14, color: fg)),
      ),
    );
  }
}

class _TagRow extends StatefulWidget {
  const _TagRow({required this.entry, required this.sheet, required this.when, required this.onOpen});

  final TagEntry entry;
  final bool sheet;
  final String when;
  final VoidCallback onOpen;

  @override
  State<_TagRow> createState() => _TagRowState();
}

class _TagRowState extends State<_TagRow> {
  var _down = false;
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final lit = _down || (!touch && _over);
    final entry = widget.entry;
    final badge = tagSyncBadge(entry.state);
    final nameSize = widget.sheet ? 12.5357 : 11.6071;
    final metaStyle = TapText.sans(10.6786, height: 15, color: c.mutedFg);
    final hashText = entry.hash.isEmpty ? '' : shortHash(entry.hash);
    final subtitleText = !entry.commit
        ? '非提交对象'
        : entry.state == TagSyncState.remoteOnly
        ? '远程提交'
        : entry.subject;
    final semantics = [
      entry.name,
      ?badge,
      if (hashText.isNotEmpty) hashText,
      if (subtitleText.isNotEmpty) subtitleText,
      if (widget.when.isNotEmpty) widget.when,
    ].join(' ');
    return Semantics(
      container: true,
      button: true,
      label: semantics,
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
            constraints: BoxConstraints(minHeight: widget.sheet ? 50 : (touch ? 46 : 44 * desktopPx)),
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
            decoration: BoxDecoration(
              color: lit ? c.muted : null,
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * 0.82),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          TapIconView(TapIcon.tag, size: 13.5, color: c.mutedFg),
                          const SizedBox(width: 7),
                          Expanded(
                            child: Text(
                              entry.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TapText.mono(
                                nameSize,
                                height: nameSize * 1.4,
                                weight: FontWeight.w500,
                                color: lit ? c.fg : c.fg2,
                              ),
                            ),
                          ),
                          if (badge != null) ...[const SizedBox(width: 8), _TagBadge(state: entry.state, text: badge)],
                          if (widget.when.isNotEmpty) ...[
                            const SizedBox(width: 8),
                            Text(widget.when, style: metaStyle),
                          ],
                        ],
                      ),
                      if (hashText.isNotEmpty || subtitleText.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Padding(
                          padding: const EdgeInsets.only(left: 20.5),
                          child: Row(
                            children: [
                              if (hashText.isNotEmpty)
                                Text(hashText, style: TapText.mono(10.4, height: 14.5, color: c.mutedFg)),
                              if (hashText.isNotEmpty && subtitleText.isNotEmpty) Text(' · ', style: metaStyle),
                              if (subtitleText.isNotEmpty)
                                Expanded(
                                  child: Text(
                                    subtitleText,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: metaStyle,
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                Opacity(opacity: 0.6, child: TapIconView(TapIcon.chevronRight, size: 14, color: c.mutedFg)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 新建標籤表單（提交選單與標籤清單共用）：
/// - 有遠端且後端支援標籤推送時顯示「同时推送到 <远程>」，記住上次選擇。
/// - 建立成功但推送失敗時停留在表單，明確告知標籤已在本地建立並提供「再次推送」。
class TagCreateForm extends StatefulWidget {
  const TagCreateForm({
    super.key,
    required this.menus,
    required this.levels,
    required this.hash,
    required this.busy,
    this.initialRemotes,
    this.initialDefaultRemote,
    this.popOnDone = false,
    this.onCreated,
  });

  final GitMenus menus;
  final DropLevels levels;
  final String hash;
  final bool busy;
  final List<String>? initialRemotes;
  final String? initialDefaultRemote;
  final bool popOnDone;
  final VoidCallback? onCreated;

  @override
  State<TagCreateForm> createState() => _TagCreateFormState();
}

class _TagCreateFormState extends State<TagCreateForm> {
  final _name = TextEditingController();
  final _message = TextEditingController();

  List<String> _remotes = const [];
  String? _remote;
  var _push = false;
  var _pushSupported = false;

  ({Object error, GitTask work})? _createFailure;

  /// 建立成功但推送失敗時的狀態：保留已建立的標籤名稱、目標遠端與錯誤，供「再次推送」。
  ({String name, String remote, Object error})? _pushFailure;

  @override
  void initState() {
    super.initState();
    _name.addListener(() => setState(() {}));
    _push = widget.menus.prefs?.gitTagPush ?? false;
    final supplied = widget.initialRemotes;
    if (supplied != null) {
      _pushSupported = true;
      _remotes = supplied;
      _remote = _pickRemote(supplied, widget.initialDefaultRemote);
    } else if (widget.menus.space.capabilities['gitTags'] != false) {
      unawaited(_probeRemotes());
    }
  }

  @override
  void dispose() {
    _name.dispose();
    _message.dispose();
    super.dispose();
  }

  String? _pickRemote(List<String> remotes, String? preferred) {
    if (preferred != null && remotes.contains(preferred)) return preferred;
    return remotes.isEmpty ? null : remotes.first;
  }

  Future<void> _probeRemotes() async {
    try {
      final json = await gitGetOrNullIfMissing<Map<String, dynamic>>(
        widget.menus.space,
        '${gitBase(widget.menus.session)}/tags',
      );
      if (!mounted || json == null || json['tags'] is! List) return;
      final parsed = LocalTagsResult.fromJson(json);
      setState(() {
        _pushSupported = true;
        _remotes = parsed.remotes;
        _remote = _pickRemote(parsed.remotes, parsed.defaultRemote);
      });
    } catch (_) {
      // 探測遠端失敗時不阻擋本地建立標籤，僅不顯示推送選項。
    }
  }

  void _finish() {
    if (!widget.levels.open) return;
    if (widget.popOnDone) {
      widget.levels.pop();
    } else {
      widget.levels.close();
    }
  }

  Future<void> _submit() async {
    final name = _name.text.trim();
    if (name.isEmpty || widget.busy) return;
    final shouldPush = _pushSupported && _remotes.isNotEmpty && _remote != null && _push;
    final targetRemote = shouldPush ? _remote! : null;
    if (_pushSupported && _remotes.isNotEmpty) {
      widget.menus.prefs?.gitTagPush = _push;
    }
    final body = <String, Object?>{
      'name': name,
      'hash': widget.hash,
      'message': _message.text,
      if (shouldPush) 'push': true,
      'remote': ?targetRemote,
    };
    final work = GitTask(GitDoing.tag, 'tag', body);
    setState(() {
      _createFailure = null;
      _pushFailure = null;
    });
    try {
      final done = await widget.menus.runner.run(work.action, work.body, work.label);
      widget.onCreated?.call();
      final warning = done.warningError;
      if (shouldPush && warning != null) {
        if (!mounted) return;
        setState(() {
          _pushFailure = (name: name, remote: targetRemote!, error: warning);
        });
        return;
      }
      widget.menus.announce(done);
      _finish();
    } catch (error) {
      if (!mounted) return;
      setState(() => _createFailure = (error: error, work: work));
    }
  }

  Future<void> _retryPush() async {
    final pending = _pushFailure;
    if (pending == null || widget.busy) return;
    try {
      final done = await widget.menus.runner.run('pushTag', {
        'name': pending.name,
        'remote': pending.remote,
      }, 'pushTag');
      widget.menus.announce(done);
      _finish();
    } catch (error) {
      if (!mounted) return;
      setState(() => _pushFailure = (name: pending.name, remote: pending.remote, error: error));
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final k = cssPx(context);
    final labelStyle = TapText.sans(11.6071, height: 17.4107, color: c.fg2);

    final pushFailure = _pushFailure;
    if (pushFailure != null) {
      return ConstrainedBox(
        constraints: BoxConstraints(minWidth: 310 * k),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(10 * k, 8 * k, 10 * k, 6 * k),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 6 * k,
                children: [
                  Padding(
                    padding: EdgeInsets.only(top: 2 * k),
                    child: TapIconView(TapIcon.check, size: 14, color: c.success),
                  ),
                  Expanded(
                    child: Text(
                      '标签 ${pushFailure.name} 已在本地创建，但推送到 ${pushFailure.remote} 失败。',
                      style: TapText.sans(12, height: 17.5, weight: FontWeight.w500, color: c.fg),
                    ),
                  ),
                ],
              ),
            ),
            GitErrorView(error: pushFailure.error, doing: GitDoing.pushTag, busy: widget.busy),
            Padding(
              padding: EdgeInsets.fromLTRB(10 * k, 6 * k, 10 * k, 8 * k),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TapButton(label: '完成', small: true, onPressed: widget.busy ? null : _finish),
                  SizedBox(width: 8 * k),
                  TapButton(
                    label: '再次推送',
                    icon: TapIcon.arrowUpFromLine,
                    small: true,
                    primary: true,
                    spin: widget.busy,
                    onPressed: widget.busy ? null : _retryPush,
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    }

    final ready = _name.text.trim().isNotEmpty;
    final showPushOption = _pushSupported && _remotes.isNotEmpty && _remote != null;
    final createFailure = _createFailure;

    return ConstrainedBox(
      constraints: BoxConstraints(minWidth: 310 * k),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(6 * k, 4 * k, 6 * k, 6 * k),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ExcludeSemantics(child: Text('标签名称', style: labelStyle)),
                SizedBox(height: 5 * k),
                GitInput(
                  controller: _name,
                  label: '标签名称',
                  placeholder: '例如 v1.2.0',
                  mono: true,
                  autofocus: !touch,
                  onSubmitted: _submit,
                ),
                SizedBox(height: 10 * k),
                Text('打在 ${shortHash(widget.hash)} 上', style: TapText.sans(11.1429, height: 17.2714, color: c.mutedFg)),
                SizedBox(height: 10 * k),
                ExcludeSemantics(child: Text('说明（可选，填写后为附注标签）', style: labelStyle)),
                SizedBox(height: 5 * k),
                GitInput(controller: _message, label: '说明（可选，填写后为附注标签）', mono: false, lines: 2),
                if (showPushOption) ...[
                  SizedBox(height: 10 * k),
                  GitCheck(
                    value: _push,
                    label: '同时推送到 $_remote',
                    size: 11.6071,
                    onChanged: (value) {
                      setState(() => _push = value);
                      widget.menus.prefs?.gitTagPush = value;
                    },
                  ),
                  if (_push && _remotes.length > 1) ...[
                    SizedBox(height: 8 * k),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: GitSegment<String>(
                        label: '推送到哪个远程',
                        items: [for (final name in _remotes) (name, name)],
                        value: _remote!,
                        onChanged: (name) => setState(() => _remote = name),
                      ),
                    ),
                  ],
                ],
                SizedBox(height: 18 * k),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TapButton(label: '取消', small: true, onPressed: widget.levels.pop),
                    SizedBox(width: 8 * k),
                    TapButton(
                      label: '新建',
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
          if (createFailure != null)
            GitErrorView(
              error: createFailure.error,
              doing: createFailure.work.doing,
              busy: widget.busy,
              onStep: (next) =>
                  next == NextStep.retry ? _submit() : widget.menus.step(createFailure.work, next, widget.levels),
            ),
        ],
      ),
    );
  }
}
