// 從 GitHub Issues 開始新 Worktree 會話：搜尋專案對應 GitHub 倉庫的 Issues（支援打開中／已關閉／全部篩選、標題與編號搜尋、
// 正文展開預覽），選取後傳回 [GitHubIssue] 由新會話頁自動開啟 Worktree 並填入提示詞。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/services.dart' show TextInputAction;
import 'package:flutter/widgets.dart';

import '../api/api.dart';
import '../logic/format.dart' show relativeTime;
import '../logic/github_issues.dart';
import '../platform/text_input.dart';
import '../theme/theme.dart';
import '../ui/controls.dart';
import '../ui/cursor_blink.dart';
import '../ui/form.dart' show cssPx;
import '../ui/icon.dart';
import '../ui/key_focus.dart';
import '../ui/sheet.dart';
import '../ui/tap_select.dart' show TapFieldFrame;
import '../ui/theme_part.dart';
import '../ui/ui_scale.dart';
import 'session/inspector_parts.dart' show InspIconButton;

/// 打開指定專案的 GitHub Issues 選擇面板；選取某筆 Issue 後傳回該 [GitHubIssue]。
Future<GitHubIssue?> showGitHubIssuesSheet(BuildContext context, {required Api api, required String projectId}) =>
    showSheet<GitHubIssue>(
      context,
      title: '从 Issue 开始',
      wide: true,
      builder: (context) => GitHubIssuesSheet(api: api, projectId: projectId),
    );

const _issueStates = [('open', '打开中'), ('closed', '已关闭'), ('all', '全部')];

class GitHubIssuesSheet extends StatefulWidget {
  const GitHubIssuesSheet({super.key, required this.api, required this.projectId});

  final Api api;
  final String projectId;

  @override
  State<GitHubIssuesSheet> createState() => _GitHubIssuesSheetState();
}

class _GitHubIssuesSheetState extends State<GitHubIssuesSheet> {
  final _search = TextEditingController();
  final _searchFocus = FocusNode(debugLabel: 'github-issues-search');
  final _expanded = <int>{};
  Timer? _debounce;
  var _state = 'open';
  var _query = '';
  var _loading = true;
  var _requestSeq = 0;
  GitHubIssuesResponse? _response;
  String? _error;

  @override
  void initState() {
    super.initState();
    _searchFocus.addListener(_onFocusChanged);
    unawaited(_load());
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _searchFocus
      ..removeListener(_onFocusChanged)
      ..dispose();
    _search.dispose();
    super.dispose();
  }

  void _onFocusChanged() {
    if (mounted) setState(() {});
  }

  void _onSearchChanged(String raw) {
    setState(() {});
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 300), () {
      if (!mounted) return;
      final trimmed = raw.trim();
      if (trimmed == _query) return;
      _query = trimmed;
      unawaited(_load());
    });
  }

  void _submitSearch() {
    _debounce?.cancel();
    final trimmed = _search.text.trim();
    if (trimmed != _query || !_loading) {
      _query = trimmed;
      unawaited(_load());
    }
  }

  void _clearSearch() {
    _debounce?.cancel();
    _search.clear();
    if (_query.isNotEmpty) {
      _query = '';
      unawaited(_load());
    } else {
      setState(() {});
    }
  }

  Future<void> _load() async {
    final seq = ++_requestSeq;
    setState(() {
      _loading = true;
      _error = null;
    });
    final params = <String>[
      'state=${Uri.encodeQueryComponent(_state)}',
      'limit=30',
      if (_query.isNotEmpty) 'q=${Uri.encodeQueryComponent(_query)}',
    ];
    final path = '/projects/${Uri.encodeComponent(widget.projectId)}/github/issues?${params.join('&')}';
    try {
      final json = await widget.api.get<Map<String, dynamic>>(path, wait: const Duration(seconds: 20));
      if (!mounted || seq != _requestSeq) return;
      setState(() {
        _response = GitHubIssuesResponse.fromJson(json);
        _loading = false;
      });
    } catch (error) {
      if (!mounted || seq != _requestSeq) return;
      setState(() {
        _error = error is ApiError ? error.message : '$error';
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final mobile = UiScale.mobileOf(context);
    final touch = UiScale.touchOf(context);
    final dark = TapTheme.of(context).dark;
    final bottom = mobile ? MediaQuery.paddingOf(context).bottom : 0.0;
    final nowMs = clock.now().millisecondsSinceEpoch;

    final controls = Padding(
      padding: EdgeInsets.fromLTRB(20 * k, 12 * k, 20 * k, 10 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8 * k,
        children: [
          Row(
            spacing: 8 * k,
            children: [
              Expanded(
                child: Semantics(
                  label: '搜索 Issue',
                  textField: true,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: _searchFocus.requestFocus,
                    child: TapFieldFrame(
                      focused: _searchFocus.hasFocus,
                      height: touch ? 38 : 32 * k,
                      padding: EdgeInsets.fromLTRB(10 * k, 0, 4 * k, 0),
                      child: Row(
                        children: [
                          TapIconView(TapIcon.search, size: 14 * k, color: _searchFocus.hasFocus ? c.brand : c.mutedFg),
                          SizedBox(width: 6 * k),
                          Expanded(
                            child: CupertinoTextField(
                              cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                              controller: _search,
                              focusNode: _searchFocus,
                              autofocus: !touch,
                              decoration: null,
                              padding: EdgeInsets.zero,
                              style: TapText.sans(12.5357, height: 18.8036, color: c.fg),
                              placeholder: '搜索 Issue 标题、编号或关键字…',
                              placeholderStyle: TapText.sans(12.5357, height: 18.8036, color: c.mutedFg),
                              cursorColor: c.brand,
                              autocorrect: false,
                              enableSuggestions: platformEnableSuggestions(),
                              textInputAction: TextInputAction.search,
                              onChanged: _onSearchChanged,
                              onSubmitted: (_) => _submitSearch(),
                            ),
                          ),
                          if (_search.text.isNotEmpty)
                            InspIconButton(
                              icon: TapIcon.x,
                              label: '清除 Issue 搜索',
                              small: true,
                              size: 14,
                              onTap: _clearSearch,
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              TouchHitPad(
                minWidth: 36,
                minHeight: 36,
                child: InspIconButton(
                  icon: TapIcon.rotateCw,
                  label: '刷新 Issues',
                  small: true,
                  busy: _loading,
                  onTap: () => unawaited(_load()),
                ),
              ),
            ],
          ),
          RadioKeys(
            count: _issueStates.length,
            selected: _issueStates.indexWhere((s) => s.$1 == _state),
            onSelect: (index) {
              final next = _issueStates[index].$1;
              if (next == _state) return;
              setState(() => _state = next);
              unawaited(_load());
            },
            child: Semantics(
              label: 'Issue 状态筛选',
              explicitChildNodes: true,
              child: Container(
                padding: EdgeInsets.all(2 * k),
                decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusMd * k)),
                child: Row(
                  children: [
                    for (final (index, entry) in _issueStates.indexed) ...[
                      if (index > 0) SizedBox(width: 2 * k),
                      Expanded(
                        child: _StateFilterPill(
                          label: entry.$2,
                          selected: _state == entry.$1,
                          dark: dark,
                          onTap: () {
                            if (_state == entry.$1) return;
                            setState(() => _state = entry.$1);
                            unawaited(_load());
                          },
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );

    Widget body;
    final response = _response;
    if (_loading && response == null) {
      body = Padding(
        padding: EdgeInsets.fromLTRB(20 * k, 16 * k, 20 * k, 24 * k),
        child: Row(
          spacing: 8 * k,
          children: [
            Spinner(size: 16 * k, color: c.mutedFg),
            Text('正在读取 GitHub Issues…', style: TapText.sans(12.0714, height: 18.1071, color: c.mutedFg)),
          ],
        ),
      );
    } else if (_error != null) {
      body = Padding(
        padding: EdgeInsets.fromLTRB(20 * k, 8 * k, 20 * k, 24 * k),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 10 * k,
          children: [
            FormError(_error!),
            TapButton(label: '重试', icon: TapIcon.refreshCw, small: true, onPressed: () => unawaited(_load())),
          ],
        ),
      );
    } else if (response != null && !response.available) {
      body = Padding(
        padding: EdgeInsets.fromLTRB(20 * k, 8 * k, 20 * k, 24 * k),
        child: Container(
          padding: EdgeInsets.all(14 * k),
          decoration: BoxDecoration(
            color: c.surface,
            border: Border.all(color: c.border, width: k),
            borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 10 * k,
            children: [
              Padding(
                padding: EdgeInsets.only(top: 2 * k),
                child: TapIconView(TapIcon.info, size: 16 * k, color: c.mutedFg),
              ),
              Expanded(
                child: Text(
                  response.reason?.trim().isNotEmpty == true ? response.reason! : '未登录 gh 或当前项目未配置 GitHub 远程地址。',
                  style: TapText.sans(12.0714, height: 18.5, color: c.fg2),
                ),
              ),
            ],
          ),
        ),
      );
    } else if (response == null || response.issues.isEmpty) {
      final emptyText = _query.isNotEmpty
          ? '没有找到匹配「$_query」的 Issue。'
          : switch (_state) {
              'open' => '当前仓库没有打开中的 Issue。',
              'closed' => '当前仓库没有已关闭的 Issue。',
              _ => '当前仓库暂无 Issue。',
            };
      body = Padding(
        padding: EdgeInsets.fromLTRB(20 * k, 16 * k, 20 * k, 28 * k),
        child: Text(emptyText, style: TapText.sans(12.0714, height: 18.1071, color: c.mutedFg)),
      );
    } else {
      final list = ListView.separated(
        shrinkWrap: !mobile,
        padding: EdgeInsets.fromLTRB(20 * k, 4 * k, 20 * k, 20 * k + bottom),
        itemCount: response.issues.length,
        separatorBuilder: (_, _) => SizedBox(height: 8 * k),
        itemBuilder: (context, index) {
          final issue = response.issues[index];
          final isOpen = _expanded.contains(issue.number);
          return _IssueCard(
            issue: issue,
            expanded: isOpen,
            nowMs: nowMs,
            onToggleExpand: () => setState(() {
              if (isOpen) {
                _expanded.remove(issue.number);
              } else {
                _expanded.add(issue.number);
              }
            }),
            onPick: () => Navigator.of(context).pop(issue),
          );
        },
      );
      body = mobile
          ? Expanded(child: list)
          : ConstrainedBox(
              constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.62),
              child: list,
            );
    }

    return DefaultTextStyle.merge(
      style: const TextStyle(leadingDistribution: TextLeadingDistribution.even),
      child: Column(
        mainAxisSize: mobile ? MainAxisSize.max : MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          controls,
          Container(height: k, color: c.border),
          body,
        ],
      ),
    );
  }
}

class _StateFilterPill extends StatelessWidget {
  const _StateFilterPill({required this.label, required this.selected, required this.dark, required this.onTap});

  final String label;
  final bool selected;
  final bool dark;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    return FocusTap(
      onTap: onTap,
      traverse: selected,
      radius: TapSizes.radiusSm * k,
      unit: k,
      child: Semantics(
        container: true,
        inMutuallyExclusiveGroup: true,
        checked: selected,
        label: label,
        onTap: onTap,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: ThemePart(
            part: 'segment',
            states: {if (selected) 'selected'},
            effects: false,
            builder: (context, part) {
              final bg = selected ? (dark ? c.borderStrong : c.panelBg) : null;
              return Container(
                height: (touch ? 32 : 26) * k,
                alignment: Alignment.center,
                decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
                child: Text(
                  PartText.text(part, label),
                  style: PartText.style(
                    part,
                    TapText.sans(
                      11.6071,
                      height: 17.4107,
                      weight: selected ? FontWeight.w600 : FontWeight.w400,
                      letterSpacing: noSpacing,
                      color: selected ? c.fg : c.fg2,
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

Color? _parseHexColor(String raw) {
  final cleaned = raw.trim().replaceFirst('#', '');
  if (cleaned.length != 6) return null;
  final val = int.tryParse(cleaned, radix: 16);
  if (val == null) return null;
  return Color(0xff000000 | val);
}

class _IssueCard extends StatefulWidget {
  const _IssueCard({
    required this.issue,
    required this.expanded,
    required this.nowMs,
    required this.onToggleExpand,
    required this.onPick,
  });

  final GitHubIssue issue;
  final bool expanded;
  final int nowMs;
  final VoidCallback onToggleExpand;
  final VoidCallback onPick;

  @override
  State<_IssueCard> createState() => _IssueCardState();
}

class _IssueCardState extends State<_IssueCard> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final issue = widget.issue;
    final openState = issue.state != 'closed';
    final updatedTime = DateTime.tryParse(issue.updatedAt);
    final metaParts = <String>[
      if (issue.author.isNotEmpty) issue.author,
      if (updatedTime != null) relativeTime(updatedTime.millisecondsSinceEpoch, widget.nowMs),
    ];
    final hasBody = issue.body.trim().isNotEmpty;

    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: Container(
        padding: EdgeInsets.all(12 * k),
        decoration: BoxDecoration(
          color: _hover && !touch ? mix(c.muted, 0.45, c.surface) : c.surface,
          border: Border.all(color: _hover && !touch ? c.borderStrong : c.border, width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8 * k,
          children: [
            FocusTap(
              onTap: widget.onPick,
              radius: TapSizes.radiusSm * k,
              unit: k,
              child: Semantics(
                container: true,
                button: true,
                label: '#${issue.number} ${issue.title}',
                onTap: widget.onPick,
                excludeSemantics: true,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: widget.onPick,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 6 * k,
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: 6 * k,
                        children: [
                          Padding(
                            padding: EdgeInsets.only(top: 2.5 * k),
                            child: TapIconView(
                              openState ? TapIcon.circleDot : TapIcon.circleCheck,
                              size: 14 * k,
                              color: openState ? c.success : c.mutedFg,
                            ),
                          ),
                          Text(
                            '#${issue.number}',
                            style: TapText.mono(12.0714, height: 18.5, weight: FontWeight.w600, color: c.mutedFg),
                          ),
                          Expanded(
                            child: Text(
                              issue.title,
                              style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w600, color: c.fg),
                            ),
                          ),
                        ],
                      ),
                      if (issue.labels.isNotEmpty || metaParts.isNotEmpty)
                        Wrap(
                          spacing: 6 * k,
                          runSpacing: 4 * k,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            for (final label in issue.labels) _IssueLabelPill(label: label),
                            if (metaParts.isNotEmpty)
                              Text(
                                metaParts.join(' · '),
                                style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg),
                              ),
                          ],
                        ),
                    ],
                  ),
                ),
              ),
            ),
            if (widget.expanded && hasBody)
              Container(
                constraints: BoxConstraints(maxHeight: 160 * k),
                padding: EdgeInsets.all(10 * k),
                decoration: BoxDecoration(
                  color: c.bg,
                  border: Border.all(color: c.border, width: k),
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                ),
                child: SingleChildScrollView(
                  child: Text(issue.body.trim(), style: TapText.sans(11.6071, height: 17.8, color: c.fg2)),
                ),
              ),
            Row(
              children: [
                if (hasBody)
                  Semantics(
                    container: true,
                    button: true,
                    expanded: widget.expanded,
                    label: '${widget.expanded ? '收起内容' : '展开内容'} #${issue.number}',
                    onTap: widget.onToggleExpand,
                    excludeSemantics: true,
                    child: TapTextButton(
                      label: widget.expanded ? '收起内容' : '展开内容',
                      icon: widget.expanded ? TapIcon.chevronUp : TapIcon.chevronDown,
                      iconSize: 13 * k,
                      gap: 4 * k,
                      size: 11.1429,
                      height: 28 * k,
                      onPressed: widget.onToggleExpand,
                    ),
                  ),
                const Spacer(),
                Semantics(
                  container: true,
                  button: true,
                  label: '以此建立会话 #${issue.number}',
                  onTap: widget.onPick,
                  excludeSemantics: true,
                  child: TapButton(
                    label: '以此建立会话',
                    icon: TapIcon.gitBranchPlus,
                    iconSize: 13 * k,
                    small: true,
                    primary: true,
                    onPressed: widget.onPick,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _IssueLabelPill extends StatelessWidget {
  const _IssueLabelPill({required this.label});

  final GitHubIssueLabel label;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final parsed = _parseHexColor(label.color);
    final bg = parsed == null ? c.muted : mix(parsed, 0.18, c.panelBg);
    final border = parsed == null ? c.border : mix(parsed, 0.45, c.border);
    final fg = parsed == null ? c.fg2 : mix(parsed, 0.65, c.fg);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: 1.5 * k),
      decoration: BoxDecoration(
        color: bg,
        border: Border.all(color: border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusPill),
      ),
      child: Text(
        label.name,
        style: TapText.sans(10.2143, height: 15.3214, weight: FontWeight.w500, letterSpacing: noSpacing, color: fg),
      ),
    );
  }
}
