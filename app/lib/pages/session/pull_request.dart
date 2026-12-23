// PR 與 CI（用伺服器上的 gh）。對應 web/src/PullRequest.tsx（Checks、PullCard、PullStrip、PullSection）、git.ts 的
// usePullInfo 與 git.css 的 .pull-*：
// - 「Git」頂部一條：在功能分支上，有 PR 時寫編號、狀態、審查與 CI，沒有時「建立 PR…」（還沒推送的先推送）；在預設分支上寫
//   最新提交的 CI。gh 用不了時只在功能分支上說原因。
// - 交付卡上的「PR 与 CI」：這個會話所在分支的 PR 與 CI；沒有 PR 時是最新提交的 CI。
// 讀的時機：打開時讀一次，git 的狀態一變（推送、提交）跟著重讀；CI 還在跑或排隊時每 30 秒再看一次。
// 點擊 PR 或工作流程會透過 openUrl 開啟 GitHub 頁面。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../logic/git.dart';
import '../../state/git_feed.dart';
import '../../state/git_runner.dart';
import '../../state/workspace.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart' show Spinner, TapButton, TapTextButton, mix;
import '../../ui/form.dart' show cssPx;
import '../../ui/git_notice.dart';
import '../../ui/icon.dart';
import '../../ui/ui_scale.dart';
import '../../ui/key_focus.dart';
import 'approval.dart' show NoteField;
import 'commit_box.dart' show GitCheck;

const _clear = Color(0x00000000);

const _stateLabel = {'open': '打开中', 'closed': '已关闭', 'merged': '已合并'};
const _reviewLabel = {'approved': '已批准', 'changes_requested': '要求修改', 'review_required': '等审查'};

/// 讀目前分支的 PR 與 CI（`GET /sessions/{id}/git/pr`）：git 的狀態一變重讀；CI 進行中或排隊時每 30 秒再看一次；
/// 剛推送後上游與本機同步但尚未建立 Actions 時，每 15 秒重試一次（最多 2 分鐘）並保留等待狀態。
class PullLoader extends StatefulWidget {
  const PullLoader({
    super.key,
    required this.space,
    required this.session,
    required this.git,
    required this.builder,
    this.enabled = true,
  });

  /// 不是 git 倉庫時不讀（builder 拿到 null）。
  final bool enabled;
  final ServerSpace space;
  final String session;
  final GitFeed? git;
  final Widget Function(BuildContext context, PullInfo? info, VoidCallback reload) builder;

  @override
  State<PullLoader> createState() => _PullLoaderState();
}

class _PullLoaderState extends State<PullLoader> {
  static const _activePoll = Duration(seconds: 30);
  static const _waitingPoll = Duration(seconds: 15);
  static const _maxWaitingRetries = 8;

  PullInfo? _info;
  int? _revision;
  Timer? _poll;
  VoidCallback? _stopPr;
  ServerSpace? _watchedSpace;
  var _request = 0;
  String? _lastBranch;
  String? _lastCommit;
  List<Check> _lastChecks = const [];
  var _waitingTracked = false;
  String? _waitingCommit;
  var _waitingRetries = 0;

  bool get _useWs => widget.space.wsPr;

  @override
  void initState() {
    super.initState();
    widget.git?.addListener(_gitChanged);
    _revision = widget.git?.revision;
    if (widget.enabled) {
      if (_useWs) {
        _startWs();
      } else {
        _load();
      }
    }
  }

  @override
  void didUpdateWidget(PullLoader old) {
    super.didUpdateWidget(old);
    if (old.git != widget.git) {
      old.git?.removeListener(_gitChanged);
      widget.git?.addListener(_gitChanged);
      _revision = widget.git?.revision;
    }
    final targetChanged = old.space != widget.space || old.session != widget.session;
    if (targetChanged) {
      _stopWs();
      _poll?.cancel();
      _poll = null;
      _info = null;
    }
    if (!widget.enabled) {
      _stopWs();
      _poll?.cancel();
      _poll = null;
    } else if (!old.enabled || targetChanged) {
      if (_useWs) {
        _startWs();
      } else {
        _load();
      }
    }
  }

  @override
  void dispose() {
    widget.git?.removeListener(_gitChanged);
    _stopWs();
    _poll?.cancel();
    super.dispose();
  }

  void _startWs() {
    if (_watchedSpace == widget.space && _stopPr != null) return;
    _stopWs();
    _poll?.cancel();
    _poll = null;
    _watchedSpace = widget.space;
    widget.space.listen(_onPrEvent);
    _stopPr = widget.space.watchPr(widget.session);
    final cached = widget.space.prCache(widget.session);
    if (cached != null) {
      _applyInfo(PullInfo.fromJson(cached), allowPoll: false, notify: false);
    }
  }

  void _stopWs() {
    _watchedSpace?.unlisten(_onPrEvent);
    _watchedSpace = null;
    _stopPr?.call();
    _stopPr = null;
  }

  void _onPrEvent(Map<String, dynamic> message) {
    if (!mounted ||
        !widget.enabled ||
        message['type'] != 'pr' ||
        message['id'] != widget.session ||
        message['info'] is! Map) {
      return;
    }
    _poll?.cancel();
    _poll = null;
    _applyInfo(PullInfo.fromJson((message['info'] as Map).cast<String, dynamic>()), allowPoll: false);
  }

  void _gitChanged() {
    if (widget.git?.revision == _revision) return;
    _revision = widget.git?.revision;
    if (!widget.enabled) return;
    if (_useWs) {
      widget.space.refreshPr(widget.session);
    } else {
      _load();
    }
  }

  void _reload() {
    if (!widget.enabled) return;
    if (_useWs) {
      widget.space.refreshPr(widget.session);
    } else {
      _load();
    }
  }

  void _applyInfo(PullInfo raw, {bool fromRetry = false, bool allowPoll = true, bool notify = true}) {
    var display = raw;
    if (raw.pr != null) {
      _waitingTracked = false;
      _waitingCommit = null;
      _waitingRetries = 0;
      if (allowPoll && raw.pr!.checks.any((check) => check.isActive)) {
        _poll = Timer(_activePoll, () => _load(fromRetry: true));
      }
    } else if (raw.checks.isNotEmpty) {
      _lastBranch = raw.branch;
      _lastCommit = raw.commit;
      _lastChecks = raw.checks;
      _waitingTracked = false;
      _waitingCommit = null;
      _waitingRetries = 0;
      if (allowPoll && raw.checks.any((check) => check.isActive)) {
        _poll = Timer(_activePoll, () => _load(fromRetry: true));
      }
    } else if (raw.waitingForRuns) {
      // 僅在提交改變時重置重試次數；同一提交已等滿 2 分鐘後，後續 git 狀態重讀不再重新等待。
      final sameCommit = _waitingTracked && _waitingCommit == raw.commit;
      if (!sameCommit) {
        _waitingTracked = true;
        _waitingCommit = raw.commit;
        _waitingRetries = 0;
      } else if (fromRetry) {
        _waitingRetries++;
      }
      if (!allowPoll || _waitingRetries < _maxWaitingRetries) {
        final keepPrevious = _lastBranch == raw.branch && _lastChecks.isNotEmpty && _lastCommit != raw.commit;
        if (keepPrevious) {
          display = raw.withWaiting(waitingForRuns: true, previousCommit: _lastCommit, previousChecks: _lastChecks);
        }
        if (allowPoll) _poll = Timer(_waitingPoll, () => _load(fromRetry: true));
      } else {
        // 超過 2 分鐘仍無工作流程建立，停止重試並收起等待提示。
        display = raw.withWaiting(waitingForRuns: false);
      }
    } else {
      _waitingTracked = false;
      _waitingCommit = null;
      _waitingRetries = 0;
    }
    if (notify) {
      setState(() => _info = display);
    } else {
      _info = display;
    }
  }

  Future<void> _load({bool fromRetry = false}) async {
    if (!widget.enabled) return;
    final request = ++_request;
    _revision = widget.git?.revision;
    _poll?.cancel();
    _poll = null;
    try {
      final json = await gitGet<Map<String, dynamic>>(widget.space, '${gitBase(widget.session)}/pr');
      if (!mounted || request != _request) return;
      _applyInfo(PullInfo.fromJson(json), fromRetry: fromRetry, allowPoll: !_useWs);
    } catch (_) {
      // 讀不到（舊的後端、不是 git 倉庫）：不畫這一條。
    }
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, widget.enabled ? _info : null, _reload);
}

Color _checkStateColor(TapColors c, String state) => switch (state) {
  'pass' => c.success,
  'fail' => c.destructive,
  'pending' => mix(c.warning, 0.7, c.fg),
  _ => c.mutedFg,
};

String _summaryState(({int pass, int fail, int pending, int queued, int skip}) tally) {
  if (tally.fail > 0) return 'fail';
  if (tally.pending > 0) return 'pending';
  if (tally.queued > 0) return 'queued';
  if (tally.pass > 0) return 'pass';
  return 'skip';
}

String _tallyText(({int pass, int fail, int pending, int queued, int skip}) tally) {
  final parts = [
    if (tally.pass > 0) '${tally.pass} 通过',
    if (tally.fail > 0) '${tally.fail} 失败',
    if (tally.pending > 0) '${tally.pending} 进行中',
    if (tally.queued > 0) '${tally.queued} 排队',
    if (tally.skip > 0) '${tally.skip} 略过',
  ];
  return parts.join(' · ');
}

/// 一項檢查的圖示：通过綠、失败紅、进行中轉圈（警告色混字色）、排队灰時鐘、略过灰減號。
class _CheckIcon extends StatelessWidget {
  const _CheckIcon(this.state);

  final String state;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return switch (state) {
      'pass' => TapIconView(TapIcon.circleCheck, size: 14 * k, stroke: 2, color: c.success),
      'fail' => TapIconView(TapIcon.circleX, size: 14 * k, stroke: 2, color: c.destructive),
      'pending' => Spinner(size: 14 * k, color: mix(c.warning, 0.7, c.fg)),
      'queued' => TapIconView(TapIcon.clock, size: 14 * k, stroke: 2, color: c.mutedFg),
      _ => TapIconView(TapIcon.circleMinus, size: 14 * k, stroke: 2, color: c.mutedFg),
    };
  }
}

/// 單一工作流程列：圖示、名稱、用時、狀態與外部連結。
class _CheckRow extends StatefulWidget {
  const _CheckRow({required this.check, required this.onLink, this.now});

  final Check check;
  final ValueChanged<String> onLink;
  final DateTime? now;

  @override
  State<_CheckRow> createState() => _CheckRowState();
}

class _CheckRowState extends State<_CheckRow> {
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final check = widget.check;
    final displayState = check.displayState;
    final stateText = checkStateLabel(check.state, queued: check.queued);
    final duration = checkDurationText(check, now: widget.now);
    final stateColor = _checkStateColor(c, displayState);
    final nameStyle = TapText.sans(11.6071, height: 17.4107, color: c.fg);
    final metaStyle = TapText.sans(10.6786, height: 16.0179, color: stateColor);
    final timeStyle = TapText.mono(10.2143, height: 15.3214, color: c.mutedFg);
    final url = check.url;
    final semanticsLabel = [check.name, stateText, ?duration].join('，');
    return FocusTap(
      onTap: url == null ? null : () => widget.onLink(url),
      radius: TapSizes.radiusSm * 7 / 8 * k,
      unit: k,
      space: false,
      child: Semantics(
        container: true,
        link: url != null,
        label: semanticsLabel,
        hint: url == null ? null : '在 GitHub 打开',
        onTap: url == null ? null : () => widget.onLink(url),
        excludeSemantics: true,
        child: MouseRegion(
          cursor: url == null ? SystemMouseCursors.basic : SystemMouseCursors.click,
          onEnter: (_) => setState(() => _over = true),
          onExit: (_) => setState(() => _over = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: url == null ? null : () => widget.onLink(url),
            child: Container(
              constraints: BoxConstraints(minHeight: 26 * 13 / 14),
              padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 3 * k),
              decoration: BoxDecoration(
                color: url != null && _over && !touch ? c.muted : null,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * k),
              ),
              child: Row(
                children: [
                  _CheckIcon(displayState),
                  SizedBox(width: 6 * k),
                  Expanded(
                    child: Text(check.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: nameStyle),
                  ),
                  if (duration != null) ...[SizedBox(width: 6 * k), Text(duration, style: timeStyle)],
                  SizedBox(width: 6 * k),
                  Text(stateText, style: metaStyle),
                  if (url != null) ...[
                    SizedBox(width: 4 * k),
                    TapIconView(TapIcon.externalLink, size: 11 * k, color: c.mutedFg),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 檢查的合計，一行：「CI 3 通过 · 1 失败 · 1 进行中」；點了展開每一項（給 PR 卡片使用）。
class Checks extends StatefulWidget {
  const Checks({super.key, required this.checks, required this.onLink, this.label = 'CI', this.now});

  final List<Check> checks;
  final String label;
  final ValueChanged<String> onLink;
  final DateTime? now;

  @override
  State<Checks> createState() => _ChecksState();
}

class _ChecksState extends State<Checks> {
  var _open = false;
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final checks = widget.checks;
    if (checks.isEmpty) return const SizedBox.shrink();
    final tally = checkTally(checks);
    final text = '${widget.label} ${_tallyText(tally)}';
    final style = TapText.sans(11.6071, height: 17.4107, color: c.fg2);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        FocusTap(
          onTap: () => setState(() => _open = !_open),
          radius: TapSizes.radiusSm * 7 / 8 * k,
          unit: k,
          child: Semantics(
            container: true,
            button: true,
            expanded: _open,
            label: text,
            onTap: () => setState(() => _open = !_open),
            excludeSemantics: true,
            child: MouseRegion(
              onEnter: (_) => setState(() => _over = true),
              onExit: (_) => setState(() => _over = false),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => setState(() => _open = !_open),
                child: Container(
                  constraints: BoxConstraints(minHeight: 26 * 13 / 14),
                  padding: EdgeInsets.fromLTRB(2 * k, 0, 6 * k, 0),
                  decoration: BoxDecoration(
                    color: _over && !touch ? c.muted : null,
                    borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * k),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      TapIconView(
                        _open ? TapIcon.chevronDown : TapIcon.chevronRight,
                        size: 13 * k,
                        stroke: 2,
                        color: c.fg2,
                      ),
                      SizedBox(width: 5 * k),
                      _CheckIcon(_summaryState(tally)),
                      SizedBox(width: 5 * k),
                      Flexible(child: Text(text, style: style)),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
        if (_open)
          Padding(
            padding: EdgeInsets.fromLTRB(16 * k, 2 * k, 0, 2 * k),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 1 * k,
              children: [for (final check in checks) _CheckRow(check: check, onLink: widget.onLink, now: widget.now)],
            ),
          ),
      ],
    );
  }
}

/// 右側欄「Git」分頁的「GitHub Actions」區塊：直接列出工作流程名稱、狀態與用時，並標明對應提交與本機領先／落後數。
class ActionsSection extends StatefulWidget {
  const ActionsSection({super.key, required this.info, required this.onLink, this.initiallyExpanded = true, this.now});

  final PullInfo info;
  final ValueChanged<String> onLink;
  final bool initiallyExpanded;
  final DateTime? now;

  @override
  State<ActionsSection> createState() => _ActionsSectionState();
}

class _ActionsSectionState extends State<ActionsSection> {
  static const _initialLimit = 6;

  late var _open = widget.initiallyExpanded;
  var _showAll = false;
  var _over = false;

  @override
  Widget build(BuildContext context) {
    final info = widget.info;
    final waiting = info.waitingForRuns && info.checks.isEmpty;
    final checks = waiting ? info.previousChecks : info.checks;
    if (!waiting && checks.isEmpty) return const SizedBox.shrink();
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final tally = checkTally(checks);
    final summaryState = waiting ? 'pending' : _summaryState(tally);
    final summaryText = waiting ? '等待开始' : _tallyText(tally);
    final commitParts = actionsCommitParts(info);
    final previousHash = waiting ? shortCommitHash(info.previousCommit) : null;
    final visible = _showAll || checks.length <= _initialLimit ? checks : checks.sublist(0, _initialLimit);
    final hidden = checks.length - visible.length;
    final headerLabel = 'GitHub Actions，$summaryText';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        FocusTap(
          onTap: () => setState(() => _open = !_open),
          radius: TapSizes.radiusSm * 7 / 8 * k,
          unit: k,
          child: Semantics(
            container: true,
            button: true,
            expanded: _open,
            label: headerLabel,
            onTap: () => setState(() => _open = !_open),
            excludeSemantics: true,
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              onEnter: (_) => setState(() => _over = true),
              onExit: (_) => setState(() => _over = false),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => setState(() => _open = !_open),
                child: Container(
                  constraints: BoxConstraints(minHeight: 26 * 13 / 14),
                  padding: EdgeInsets.symmetric(horizontal: 2 * k, vertical: 2 * k),
                  decoration: BoxDecoration(
                    color: _over && !touch ? c.muted : null,
                    borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * k),
                  ),
                  child: Row(
                    children: [
                      TapIconView(
                        _open ? TapIcon.chevronDown : TapIcon.chevronRight,
                        size: 13 * k,
                        stroke: 2,
                        color: c.fg2,
                      ),
                      SizedBox(width: 5 * k),
                      _CheckIcon(summaryState),
                      SizedBox(width: 5 * k),
                      Text(
                        'GitHub Actions',
                        style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w600, color: c.fg),
                      ),
                      SizedBox(width: 8 * k),
                      Expanded(
                        child: Text(
                          summaryText,
                          textAlign: TextAlign.end,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(10.6786, height: 16.0179, color: _checkStateColor(c, summaryState)),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
        if (commitParts != null)
          Padding(
            padding: EdgeInsets.fromLTRB(6 * k, 2 * k, 4 * k, _open ? 4 * k : 0),
            child: Text.rich(
              TextSpan(
                children: [
                  TextSpan(text: commitParts.prefix),
                  if (commitParts.hash != null) ...[
                    const TextSpan(text: ' '),
                    TextSpan(
                      text: commitParts.hash,
                      style: TapText.mono(10.6786, height: 16.0179, color: c.fg2),
                    ),
                  ],
                  if (waiting)
                    const TextSpan(text: ' · 等待 GitHub Actions 开始')
                  else if (commitParts.detail != null)
                    TextSpan(text: ' · ${commitParts.detail}'),
                ],
              ),
              style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg),
            ),
          ),
        if (_open) ...[
          if (waiting && checks.isEmpty)
            Padding(
              padding: EdgeInsets.fromLTRB(6 * k, 2 * k, 4 * k, 2 * k),
              child: Text('正在等待 GitHub 建立工作流程，将自动刷新。', style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg)),
            )
          else ...[
            if (waiting && checks.isNotEmpty)
              Padding(
                padding: EdgeInsets.fromLTRB(6 * k, 0, 4 * k, 2 * k),
                child: Text.rich(
                  TextSpan(
                    children: [
                      const TextSpan(text: '以下为上一提交'),
                      if (previousHash != null) ...[
                        const TextSpan(text: ' '),
                        TextSpan(
                          text: previousHash,
                          style: TapText.mono(10.6786, height: 16.0179, color: c.fg2),
                        ),
                      ],
                      const TextSpan(text: ' 的记录'),
                    ],
                  ),
                  style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg),
                ),
              ),
            for (final check in visible) _CheckRow(check: check, onLink: widget.onLink, now: widget.now),
            if (hidden > 0)
              Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: EdgeInsets.only(left: 4 * k, top: 2 * k),
                  child: TapTextButton(
                    label: '展开其余 $hidden 项',
                    size: 10.6786,
                    height: 24,
                    onPressed: () => setState(() => _showAll = true),
                  ),
                ),
              ),
          ],
        ],
      ],
    );
  }
}

/// 一個 PR：編號與標題（點了到 GitHub）、狀態、審查結果、CI。
class PullCard extends StatelessWidget {
  const PullCard({super.key, required this.pull, required this.onLink});

  final Pull pull;
  final ValueChanged<String> onLink;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final draft = pull.draft && pull.state == 'open';
    Widget pill(String text, {Color? tint}) => Container(
      padding: EdgeInsets.symmetric(horizontal: 7 * k),
      decoration: BoxDecoration(
        color: tint == null ? c.muted : mix(tint, tint == c.destructive ? 0.12 : 0.14, _clear),
        borderRadius: BorderRadius.circular(TapSizes.radiusPill),
      ),
      child: Text(
        text,
        style: TapText.sans(10.6786, height: 10.6786 * 1.7, color: tint ?? c.fg2),
      ),
    );
    final stateTint = draft
        ? null
        : switch (pull.state) {
            'open' => c.success,
            'merged' => c.brand,
            'closed' => c.destructive,
            _ => null,
          };
    final reviewTint = switch (pull.review) {
      'approved' => c.success,
      'changes_requested' => c.destructive,
      _ => null,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 4 * k,
      children: [
        FocusTap(
          onTap: () => onLink(pull.url),
          unit: k,
          space: false,
          child: Semantics(
            container: true,
            link: true,
            label: '#${pull.number} ${pull.title}',
            hint: '在 GitHub 打开',
            onTap: () => onLink(pull.url),
            excludeSemantics: true,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => onLink(pull.url),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: EdgeInsets.only(top: 1 * k),
                    child: TapIconView(TapIcon.gitPullRequest, size: 15 * k, color: c.success),
                  ),
                  SizedBox(width: 6 * k),
                  Expanded(
                    child: Text.rich(
                      TextSpan(
                        children: [
                          TextSpan(
                            text: '#${pull.number}',
                            style: TextStyle(fontWeight: tapWeight(FontWeight.w700)),
                          ),
                          TextSpan(text: ' ${pull.title}'),
                          WidgetSpan(
                            alignment: PlaceholderAlignment.middle,
                            child: Padding(
                              padding: EdgeInsets.only(left: 4 * k),
                              child: TapIconView(TapIcon.externalLink, size: 12 * k, color: c.mutedFg),
                            ),
                          ),
                        ],
                      ),
                      style: TapText.sans(11.6071, height: 17.4107, color: c.fg),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        Padding(
          padding: EdgeInsets.only(left: 21 * k),
          child: Wrap(
            spacing: 6 * k,
            runSpacing: 6 * k,
            children: [
              pill(draft ? '草稿' : (_stateLabel[pull.state] ?? pull.state), tint: stateTint),
              if (_reviewLabel[pull.review] case final review?) pill(review, tint: reviewTint),
            ],
          ),
        ),
        Checks(checks: pull.checks, onLink: onLink),
      ],
    );
  }
}

/// 「Git」頂部的 PR 列（`.pull-strip`）：上下 8、左右 12，底下一條線。
class PullStrip extends StatefulWidget {
  const PullStrip({
    super.key,
    required this.info,
    required this.status,
    required this.runner,
    required this.onReload,
    required this.onLink,
    this.now,
  });

  final PullInfo? info;
  final GitStatus status;
  final GitRunner runner;
  final VoidCallback onReload;
  final ValueChanged<String> onLink;
  final DateTime? now;

  @override
  State<PullStrip> createState() => _PullStripState();
}

/// 未提交的 PR 建立表單草稿（依「會話\n分支」暫存於記憶體，切換右側欄分頁不遺失）。
typedef _PullDraft = ({String title, String body, bool draft});
final _pullDrafts = <String, _PullDraft>{};

/// 測試用：清空暫存的 PR 建立表單草稿。
@visibleForTesting
void clearPullDrafts() => _pullDrafts.clear();

class _PullStripState extends State<PullStrip> {
  /// 「建立 PR…」的表單（標題、說明、先建成草稿）；沒在寫是 null。
  TextEditingController? _title;
  final _body = TextEditingController();
  var _draft = false;
  var _error = '';

  String? get _draftKey {
    final branch = widget.info?.branch ?? widget.status.branch;
    if (branch == null || branch.isEmpty) return null;
    return '${widget.runner.session}\n$branch';
  }

  @override
  void initState() {
    super.initState();
    _body.addListener(_persistDraft);
    _restoreDraft();
  }

  @override
  void didUpdateWidget(PullStrip old) {
    super.didUpdateWidget(old);
    if (old.info?.branch != widget.info?.branch ||
        old.status.branch != widget.status.branch ||
        old.runner.session != widget.runner.session) {
      if (_title == null) _restoreDraft();
    }
    if (widget.info?.pr != null) {
      final key = _draftKey;
      if (key != null) _pullDrafts.remove(key);
    }
  }

  @override
  void dispose() {
    _body.removeListener(_persistDraft);
    _title?.dispose();
    _body.dispose();
    super.dispose();
  }

  void _restoreDraft() {
    if (widget.info?.pr != null) return;
    final key = _draftKey;
    if (key == null) return;
    final saved = _pullDrafts[key];
    if (saved == null) return;
    _title = TextEditingController(text: saved.title)..addListener(_onTitleChanged);
    _body.text = saved.body;
    _draft = saved.draft;
  }

  void _onTitleChanged() {
    _persistDraft();
    if (mounted) setState(() {});
  }

  void _persistDraft() {
    final title = _title;
    final key = _draftKey;
    if (title == null || key == null) return;
    _pullDrafts[key] = (title: title.text, body: _body.text, draft: _draft);
  }

  void _open(String branch) => setState(() {
    final key = _draftKey;
    final saved = key == null ? null : _pullDrafts[key];
    _title = TextEditingController(text: saved?.title ?? branch)..addListener(_onTitleChanged);
    _body.text = saved?.body ?? '';
    _draft = saved?.draft ?? false;
    _error = '';
    _persistDraft();
  });

  void _cancel() => setState(() {
    final key = _draftKey;
    if (key != null) _pullDrafts.remove(key);
    _title?.dispose();
    _title = null;
    _body.clear();
    _draft = false;
    _error = '';
  });

  Future<void> _create() async {
    final title = _title?.text.trim() ?? '';
    if (title.isEmpty) return;
    setState(() => _error = '');
    try {
      final done = await widget.runner.run('createPull', {
        'title': _title!.text,
        'body': _body.text,
        'draft': _draft,
      }, '建立 PR');
      if (!mounted) return;
      showGitNotice(context, done.message);
      _cancel();
      widget.onReload();
    } catch (failure) {
      if (mounted) setState(() => _error = '$failure');
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final info = widget.info;
    if (info == null) return const SizedBox.shrink();
    final feature = (info.branch ?? '').isNotEmpty && (info.base ?? '').isNotEmpty && info.branch != info.base;
    final style = TapText.sans(11.6071, height: 17.4107, color: c.fg2);
    final code = TapText.mono(11.1429, height: 17.4107, color: c.fg2);
    Widget strip(Widget child, {bool row = false}) => Container(
      padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 8 * k),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: c.border, width: 1 * k),
        ),
      ),
      child: child,
    );
    if (!info.available) {
      if (!feature) return const SizedBox.shrink();
      return strip(
        Row(
          children: [
            TapIconView(TapIcon.gitPullRequest, size: 14 * k, color: c.mutedFg),
            SizedBox(width: 6 * k),
            Expanded(
              child: Text('建 PR 要用服务器上的 gh：${info.reason ?? ''}', style: style.copyWith(color: c.mutedFg)),
            ),
          ],
        ),
      );
    }
    if (info.pr case final pull?) return strip(PullCard(pull: pull, onLink: widget.onLink));
    if (!feature) {
      return info.checks.isEmpty && !info.waitingForRuns
          ? const SizedBox.shrink()
          : strip(ActionsSection(info: info, onLink: widget.onLink, now: widget.now));
    }
    final title = _title;
    final busy = widget.runner.busy != null;
    if (title != null) {
      final status = widget.status;
      return strip(
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 6 * k,
          children: [
            Text.rich(
              TextSpan(
                children: [
                  const TextSpan(text: '把 '),
                  TextSpan(text: info.branch, style: code),
                  const TextSpan(text: ' 合进 '),
                  TextSpan(text: info.base, style: code),
                  if (status.upstream == null || status.ahead > 0) const TextSpan(text: '（先推送）'),
                ],
              ),
              style: style,
            ),
            // 標題（`.pull-input`）沒有最矮的限制，一行；說明是 textarea 的 rows=3（網頁端手機 76.5、電腦 81 高）。
            NoteField(controller: title, label: 'PR 标题', placeholder: 'PR 标题', minHeight: 0, maxLength: 256),
            NoteField(controller: _body, label: 'PR 说明', placeholder: '说明（可以不写）', rows: 3),
            if (_error.isNotEmpty)
              Semantics(
                liveRegion: true,
                child: Text(_error, style: TapText.sans(11.1429, height: 16.7143, color: c.destructive)),
              ),
            Row(
              children: [
                Expanded(
                  child: GitCheck(
                    value: _draft,
                    label: '先建成草稿',
                    onChanged: (value) {
                      setState(() => _draft = value);
                      _persistDraft();
                    },
                  ),
                ),
                TapTextButton(label: '取消', size: 11.6071, onPressed: busy ? null : _cancel),
                SizedBox(width: 8 * k),
                TapButton(
                  label: '建立 PR',
                  small: true,
                  primary: true,
                  spin: busy,
                  onPressed: title.text.trim().isEmpty || busy ? null : _create,
                ),
              ],
            ),
          ],
        ),
      );
    }
    return strip(
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          Row(
            children: [
              TapIconView(TapIcon.gitPullRequest, size: 14 * k, color: c.fg2),
              SizedBox(width: 6 * k),
              Expanded(
                child: Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(text: info.branch, style: code),
                      const TextSpan(text: ' 还没有 PR'),
                    ],
                  ),
                  style: style,
                ),
              ),
              SizedBox(width: 6 * k),
              TapButton(label: '建立 PR…', small: true, onPressed: () => _open(info.branch ?? '')),
            ],
          ),
          if (info.checks.isNotEmpty || info.waitingForRuns)
            ActionsSection(info: info, onLink: widget.onLink, now: widget.now),
        ],
      ),
    );
  }
}

/// 交付卡上的「PR 与 CI」（`.result-section`）：標題旁「在 Git 里看」；有 PR 寫 PR，沒有時是最新提交的 CI。gh 用不了、
/// 沒有 PR 也沒有 CI 時不畫。
class PullSection extends StatelessWidget {
  const PullSection({super.key, required this.info, required this.onOpenGit, required this.onLink, required this.head});

  final PullInfo? info;
  final VoidCallback onOpenGit;
  final ValueChanged<String> onLink;

  /// 交付卡小標題的字（跟其他段一樣）。
  final TextStyle head;

  static bool shown(PullInfo? info) =>
      info != null && info.available && (info.pr != null || info.checks.isNotEmpty || info.waitingForRuns);

  @override
  Widget build(BuildContext context) {
    final info = this.info;
    if (info == null || !shown(info)) return const SizedBox.shrink();
    final k = cssPx(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.only(bottom: 2 * k),
          child: Row(
            children: [
              Text('PR 与 CI', style: head),
              SizedBox(width: 8 * k),
              TapTextButton(label: '在 Git 里看', size: 11.1429, height: 24, onPressed: onOpenGit),
            ],
          ),
        ),
        // 跟交付卡其他段一樣（`.result-section`）：標題底下 2，再隔 4 才是內容。
        SizedBox(height: 4 * k),
        if (info.pr case final pull?)
          PullCard(pull: pull, onLink: onLink)
        else
          ActionsSection(info: info, onLink: onLink, initiallyExpanded: false),
      ],
    );
  }
}
