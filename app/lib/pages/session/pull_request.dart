// PR 與 CI（用伺服器上的 gh）。對應 web/src/PullRequest.tsx（Checks、PullCard、PullStrip、PullSection）、git.ts 的
// usePullInfo 與 git.css 的 .pull-*：
// - 「Git」頂部一條：在功能分支上，有 PR 時寫編號、狀態、審查與 CI，沒有時「建立 PR…」（支援目標分支預填與切換、未推送先推送）；
//   已合併或已關閉時保留 PR 卡片並允許「建立新 PR…」。
// - 既有 PR 支援：本地領先提交「推送更新」、合併衝突／落後狀態提示、編輯標題與說明、草稿與正式 PR 互轉、0.6 秒防誤觸的
//   「合并 PR…」與「关闭 PR…」、以及失敗 Actions 的「查看日志」與一鍵「交给它修」（填入輸入框，不自動送出）。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter/widgets.dart';

import '../../api/api.dart' show ApiError;
import '../../logic/git.dart';
import '../../state/git_feed.dart';
import '../../state/git_runner.dart';
import '../../state/workspace.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart' show Spinner, TapButton, TapTextButton, mix;
import '../../ui/form.dart' show cssPx;
import '../../ui/git_notice.dart';
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/option_menu.dart' show DangerButton;
import '../../ui/tap_select.dart' show TapSelect;
import '../../ui/theme_part.dart';
import '../../ui/toast.dart' show showToast;
import '../../ui/ui_scale.dart';
import 'approval.dart' show NoteField;
import 'commit_box.dart' show GitCheck;

const _clear = Color(0x00000000);

const _stateLabel = {'open': '打开中', 'closed': '已关闭', 'merged': '已合并'};
const _reviewLabel = {'approved': '已批准', 'changes_requested': '要求修改', 'review_required': '等审查'};

const _mergeMethods = [('squash', '压缩合并 Squash'), ('merge', '合并提交 Merge'), ('rebase', '变基合并 Rebase')];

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

/// 單一工作流程列：圖示、名稱、用時、狀態、外部連結，以及失敗 Actions 的日誌預覽與「交给它修」。
class _CheckRow extends StatefulWidget {
  const _CheckRow({required this.check, required this.onLink, this.space, this.session, this.onFillComposer, this.now});

  final Check check;
  final ValueChanged<String> onLink;
  final ServerSpace? space;
  final String? session;
  final ValueChanged<String>? onFillComposer;
  final DateTime? now;

  @override
  State<_CheckRow> createState() => _CheckRowState();
}

class _CheckRowState extends State<_CheckRow> {
  var _over = false;
  var _logOpen = false;
  var _loadingLog = false;
  var _fixing = false;
  PullCheckLog? _checkLog;
  String? _logError;

  bool get _canReadLog =>
      widget.space?.capabilities['prManage'] == true &&
      (widget.session ?? '').isNotEmpty &&
      canReadActionsCheckLog(widget.check);

  @override
  void didUpdateWidget(_CheckRow old) {
    super.didUpdateWidget(old);
    if (old.check.url != widget.check.url || old.check.state != widget.check.state) {
      _logOpen = false;
      _checkLog = null;
      _logError = null;
    }
  }

  Future<PullCheckLog?> _fetchLog() async {
    if (_checkLog != null) return _checkLog;
    final space = widget.space;
    final session = widget.session;
    final url = widget.check.url;
    if (space == null || session == null || url == null) return null;
    setState(() {
      _loadingLog = true;
      _logError = null;
    });
    try {
      final path =
          '${gitBase(session)}/pr/checks/log?url=${Uri.encodeQueryComponent(url)}'
          '&name=${Uri.encodeQueryComponent(widget.check.name)}';
      final json = await gitGet<Map<String, dynamic>>(space, path);
      final parsed = PullCheckLog.fromJson(json);
      if (mounted) {
        setState(() {
          _checkLog = parsed;
          _loadingLog = false;
        });
      }
      return parsed;
    } catch (error) {
      if (mounted) {
        setState(() {
          _logError = '$error';
          _loadingLog = false;
        });
      }
      return null;
    }
  }

  void _toggleLog() {
    final next = !_logOpen;
    setState(() => _logOpen = next);
    if (next && _checkLog == null && !_loadingLog) {
      unawaited(_fetchLog());
    }
  }

  Future<void> _fixWithAgent() async {
    final fill = widget.onFillComposer;
    if (fill == null || _fixing) return;
    setState(() => _fixing = true);
    try {
      final log = await _fetchLog();
      if (!mounted) return;
      if (log == null) {
        setState(() => _logOpen = true);
        return;
      }
      fill(formatCheckFixPrompt(widget.check.name, log.log));
      showToast(context, '已将失败日志填入输入框', success: true, duration: const Duration(seconds: 3));
    } finally {
      if (mounted) setState(() => _fixing = false);
    }
  }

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
    final canLog = _canReadLog;

    final mainLink = FocusTap(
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

    if (!canLog) return mainLink;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(child: mainLink),
            SizedBox(width: 4 * k),
            Semantics(
              container: true,
              button: true,
              expanded: _logOpen,
              label: '${_logOpen ? '收起日志' : '查看日志'} ${check.name}',
              onTap: _toggleLog,
              excludeSemantics: true,
              child: TapTextButton(
                label: _logOpen ? '收起日志' : '查看日志',
                size: 10.6786,
                height: 26 * k,
                padding: 5 * k,
                onPressed: _toggleLog,
              ),
            ),
            if (widget.onFillComposer != null) ...[
              SizedBox(width: 2 * k),
              Semantics(
                container: true,
                button: true,
                label: '交给它修 ${check.name}',
                onTap: _fixing ? null : () => unawaited(_fixWithAgent()),
                excludeSemantics: true,
                child: TapTextButton(
                  label: _fixing ? '正在读取…' : '交给它修',
                  size: 10.6786,
                  weight: FontWeight.w600,
                  height: 26 * k,
                  padding: 5 * k,
                  onPressed: _fixing ? null : () => unawaited(_fixWithAgent()),
                ),
              ),
            ],
          ],
        ),
        if (_logOpen)
          Container(
            margin: EdgeInsets.fromLTRB(20 * k, 4 * k, 4 * k, 6 * k),
            padding: EdgeInsets.all(8 * k),
            decoration: BoxDecoration(
              color: c.bg,
              border: Border.all(color: c.border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            ),
            child: _loadingLog
                ? Row(
                    spacing: 6 * k,
                    children: [
                      Spinner(size: 13 * k, color: c.mutedFg),
                      Text('正在读取失败日志…', style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg)),
                    ],
                  )
                : _logError != null
                ? Row(
                    spacing: 8 * k,
                    children: [
                      Expanded(
                        child: Text(_logError!, style: TapText.sans(10.6786, height: 16.0179, color: c.destructive)),
                      ),
                      TapTextButton(
                        label: '重试',
                        size: 10.6786,
                        height: 24 * k,
                        onPressed: () => unawaited(_fetchLog()),
                      ),
                    ],
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 6 * k,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              _checkLog?.truncated == true ? '失败日志（仅显示末尾摘录）' : '失败日志',
                              style: TapText.sans(10.2143, height: 15.3214, weight: FontWeight.w600, color: c.mutedFg),
                            ),
                          ),
                          Semantics(
                            container: true,
                            button: true,
                            label: '复制日志 ${check.name}',
                            onTap: () {
                              final text = _checkLog?.log ?? '';
                              unawaited(Clipboard.setData(ClipboardData(text: text)));
                              showToast(context, '已复制失败日志', success: true, duration: const Duration(seconds: 2));
                            },
                            excludeSemantics: true,
                            child: TapTextButton(
                              label: '复制日志',
                              icon: TapIcon.copy,
                              iconSize: 11 * k,
                              gap: 4 * k,
                              size: 10.2143,
                              height: 22 * k,
                              padding: 4 * k,
                              onPressed: () {
                                final text = _checkLog?.log ?? '';
                                unawaited(Clipboard.setData(ClipboardData(text: text)));
                                showToast(context, '已复制失败日志', success: true, duration: const Duration(seconds: 2));
                              },
                            ),
                          ),
                        ],
                      ),
                      ConstrainedBox(
                        constraints: BoxConstraints(maxHeight: 180 * k),
                        child: SingleChildScrollView(
                          child: Text(
                            (_checkLog?.log ?? '').trim().isEmpty ? '（无失败日志输出）' : _checkLog!.log,
                            style: TapText.mono(10.6786, height: 16.0179, color: c.fg),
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

/// 檢查的合計，一行：「CI 3 通过 · 1 失败 · 1 进行中」；點了展開每一項（給 PR 卡片使用）。
class Checks extends StatefulWidget {
  const Checks({
    super.key,
    required this.checks,
    required this.onLink,
    this.label = 'CI',
    this.space,
    this.session,
    this.onFillComposer,
    this.now,
  });

  final List<Check> checks;
  final String label;
  final ValueChanged<String> onLink;
  final ServerSpace? space;
  final String? session;
  final ValueChanged<String>? onFillComposer;
  final DateTime? now;

  @override
  State<Checks> createState() => _ChecksState();
}

class _ChecksState extends State<Checks> {
  late var _open =
      widget.space?.capabilities['prManage'] == true && widget.checks.any((check) => check.state == 'fail');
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
              children: [
                for (final check in checks)
                  _CheckRow(
                    check: check,
                    onLink: widget.onLink,
                    space: widget.space,
                    session: widget.session,
                    onFillComposer: widget.onFillComposer,
                    now: widget.now,
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

/// 右側欄「Git」分頁的「GitHub Actions」區塊：直接列出工作流程名稱、狀態與用時，並標明對應提交與本機領先／落後數。
class ActionsSection extends StatefulWidget {
  const ActionsSection({
    super.key,
    required this.info,
    required this.onLink,
    this.initiallyExpanded = true,
    this.space,
    this.session,
    this.onFillComposer,
    this.now,
  });

  final PullInfo info;
  final ValueChanged<String> onLink;
  final bool initiallyExpanded;
  final ServerSpace? space;
  final String? session;
  final ValueChanged<String>? onFillComposer;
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
            for (final check in visible)
              _CheckRow(
                check: check,
                onLink: widget.onLink,
                space: widget.space,
                session: widget.session,
                onFillComposer: widget.onFillComposer,
                now: widget.now,
              ),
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

/// 一個 PR：編號與標題（點了到 GitHub）、狀態、審查結果、合併衝突提示、未推送提交橫幅、生命週期管理與 CI。
class PullCard extends StatefulWidget {
  const PullCard({
    super.key,
    required this.pull,
    required this.onLink,
    this.info,
    this.space,
    this.session,
    this.runner,
    this.onReload,
    this.onFillComposer,
    this.readOnly = false,
    this.now,
  });

  final Pull pull;
  final ValueChanged<String> onLink;
  final PullInfo? info;
  final ServerSpace? space;
  final String? session;
  final GitRunner? runner;
  final VoidCallback? onReload;
  final ValueChanged<String>? onFillComposer;
  final bool readOnly;
  final DateTime? now;

  @override
  State<PullCard> createState() => _PullCardState();
}

class _PullCardState extends State<PullCard> {
  static const _staleCoreGrace = Duration(seconds: 5);

  Pull? _optimistic;
  Pull? _optimisticBase;
  DateTime? _optimisticAt;
  var _editing = false;
  final _editTitle = TextEditingController();
  final _editBody = TextEditingController();
  var _merging = false;
  var _mergeMethod = 'squash';
  var _deleteBranch = false;
  var _closing = false;
  var _acting = false;
  var _actionError = '';

  Pull get _pull => _optimistic ?? widget.pull;

  bool get _canManage =>
      widget.space?.capabilities['prManage'] == true && !widget.readOnly && (widget.session ?? '').isNotEmpty;

  void _clearOptimistic() {
    _optimistic = null;
    _optimisticBase = null;
    _optimisticAt = null;
  }

  @override
  void didUpdateWidget(PullCard old) {
    super.didUpdateWidget(old);
    final optimistic = _optimistic;
    if (optimistic == null) return;
    if (widget.pull.number != optimistic.number) {
      _clearOptimistic();
      return;
    }
    // 父層因其他狀態重繪、傳入的 widget.pull 並未改變時保留樂觀狀態。
    if (widget.pull.sameContent(old.pull)) return;
    // 操作剛完成的短暫空窗內，若有操作前已在途的舊輪詢結果晚到（核心欄位仍停在操作前的值），
    // 不讓舊資料蓋回而來回跳動；一旦收到追上新狀態或後續變更的 widget.pull 即清除 _optimistic。
    final base = _optimisticBase;
    final at = _optimisticAt;
    if (base != null &&
        at != null &&
        !optimistic.sameCoreFields(base) &&
        widget.pull.sameCoreFields(base) &&
        clock.now().difference(at) < _staleCoreGrace) {
      return;
    }
    _clearOptimistic();
  }

  @override
  void dispose() {
    _editTitle.dispose();
    _editBody.dispose();
    super.dispose();
  }

  void _startEdit() {
    final p = _pull;
    _editTitle.text = p.title;
    _editBody.text = p.body;
    setState(() {
      _editing = true;
      _merging = false;
      _closing = false;
      _actionError = '';
    });
  }

  Future<void> _pushUpdates() async {
    final runner = widget.runner;
    if (runner == null || runner.busy != null || widget.readOnly) return;
    setState(() => _actionError = '');
    try {
      final done = await runner.run('push', {'force': false}, 'push');
      if (!mounted) return;
      showGitNotice(context, done.message);
      widget.onReload?.call();
    } catch (error) {
      if (mounted) setState(() => _actionError = '$error');
    }
  }

  void _applyActionReply(Map<String, dynamic> json, {required Pull beforeAction}) {
    final statusMap = json['status'];
    if (statusMap is Map) {
      widget.runner?.feed?.settle(statusMap.cast<String, dynamic>());
    }
    final infoMap = json['info'];
    if (infoMap is Map) {
      final parsedInfo = PullInfo.fromJson(infoMap.cast<String, dynamic>());
      final next = parsedInfo.pr;
      if (next != null) {
        if (widget.pull.sameContent(next)) {
          _clearOptimistic();
        } else {
          _optimistic = next;
          _optimisticBase = beforeAction;
          _optimisticAt = clock.now();
        }
      }
    }
    final message = json['message'];
    if (message is String && message.isNotEmpty && mounted) {
      showGitNotice(context, message);
    }
    widget.onReload?.call();
  }

  Future<void> _patchPull(Map<String, Object?> payload) async {
    final space = widget.space;
    final session = widget.session;
    if (space == null || session == null || _acting) return;
    final beforeAction = widget.pull;
    setState(() {
      _acting = true;
      _actionError = '';
    });
    try {
      final json = await space.api.patchWithin<Map<String, dynamic>>(
        '${gitBase(session)}/pr',
        payload,
        const Duration(seconds: 30),
      );
      if (!mounted) return;
      setState(() => _editing = false);
      _applyActionReply(json, beforeAction: beforeAction);
    } on ApiError catch (error) {
      if (mounted) setState(() => _actionError = GitError.fromBody(error.body, error.message).message);
    } catch (error) {
      if (mounted) setState(() => _actionError = '$error');
    } finally {
      if (mounted) setState(() => _acting = false);
    }
  }

  Future<void> _mergePull() async {
    final space = widget.space;
    final session = widget.session;
    if (space == null || session == null || _acting) return;
    final beforeAction = widget.pull;
    setState(() {
      _acting = true;
      _actionError = '';
    });
    try {
      final json = await space.api.post<Map<String, dynamic>>('${gitBase(session)}/pr/merge', {
        'method': _mergeMethod,
        'deleteBranch': _deleteBranch,
        'number': _pull.number,
      }, const Duration(minutes: 1));
      if (!mounted) return;
      setState(() => _merging = false);
      _applyActionReply(json, beforeAction: beforeAction);
    } on ApiError catch (error) {
      if (mounted) setState(() => _actionError = GitError.fromBody(error.body, error.message).message);
    } catch (error) {
      if (mounted) setState(() => _actionError = '$error');
    } finally {
      if (mounted) setState(() => _acting = false);
    }
  }

  Future<void> _changeState(String action) async {
    final space = widget.space;
    final session = widget.session;
    if (space == null || session == null || _acting) return;
    final beforeAction = widget.pull;
    setState(() {
      _acting = true;
      _actionError = '';
    });
    try {
      final json = await space.api.post<Map<String, dynamic>>('${gitBase(session)}/pr/state', {
        'action': action,
        'number': _pull.number,
      }, const Duration(seconds: 30));
      if (!mounted) return;
      setState(() => _closing = false);
      _applyActionReply(json, beforeAction: beforeAction);
    } on ApiError catch (error) {
      if (mounted) setState(() => _actionError = GitError.fromBody(error.body, error.message).message);
    } catch (error) {
      if (mounted) setState(() => _actionError = '$error');
    } finally {
      if (mounted) setState(() => _acting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final dark = TapTheme.of(context).dark;
    final pull = _pull;
    final isOpen = pull.state == 'open';
    final draft = pull.draft && isOpen;
    final ahead = widget.info?.ahead ?? 0;
    final runnerBusy = widget.runner?.busy;

    Widget pill(String text, {Color? tint}) => Container(
      padding: EdgeInsets.symmetric(horizontal: 7 * k),
      decoration: BoxDecoration(
        color: tint == null ? c.muted : mix(tint, tint == c.destructive ? 0.12 : 0.14, _clear),
        borderRadius: BorderRadius.circular(TapSizes.radiusPill),
      ),
      child: Text(
        text,
        style: TapText.sans(10.6786, height: 10.6786 * 1.7, letterSpacing: noSpacing, color: tint ?? c.fg2),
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

    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 4 * k,
        children: [
          FocusTap(
            onTap: () => widget.onLink(pull.url),
            unit: k,
            space: false,
            child: Semantics(
              container: true,
              link: true,
              label: '#${pull.number} ${pull.title}',
              hint: '在 GitHub 打开',
              onTap: () => widget.onLink(pull.url),
              excludeSemantics: true,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => widget.onLink(pull.url),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: EdgeInsets.only(top: 1 * k),
                      child: TapIconView(
                        TapIcon.gitPullRequest,
                        size: 15 * k,
                        color: pull.state == 'merged'
                            ? c.brand
                            : pull.state == 'closed'
                            ? c.destructive
                            : c.success,
                      ),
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
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                pill(draft ? '草稿' : (_stateLabel[pull.state] ?? pull.state), tint: stateTint),
                if (_reviewLabel[pull.review] case final review?) pill(review, tint: reviewTint),
                if (isOpen && pull.mergeState == 'DIRTY') pill('存在合并冲突', tint: c.destructive),
                if (isOpen && pull.mergeState == 'BEHIND') pill('落后目标分支'),
                if ((pull.baseRef ?? '').isNotEmpty)
                  Text('→ ${pull.baseRef}', style: TapText.mono(10.6786, height: 16.0179, color: c.mutedFg)),
              ],
            ),
          ),
          if (isOpen && ahead > 0)
            Container(
              padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 7 * k),
              decoration: BoxDecoration(
                color: c.brandSoft,
                border: Border.all(color: mix(c.brand, 0.3, c.border), width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              child: Row(
                spacing: 8 * k,
                children: [
                  TapIconView(TapIcon.arrowUpFromLine, size: 14 * k, color: c.brand),
                  Expanded(
                    child: Text('本地有 $ahead 个提交尚未推送至 PR', style: TapText.sans(11.1429, height: 16.7143, color: c.fg)),
                  ),
                  if (widget.runner != null)
                    TapButton(
                      label: runnerBusy == 'push' ? '正在推送…' : '推送更新',
                      small: true,
                      primary: true,
                      spin: runnerBusy == 'push',
                      onPressed: widget.readOnly || runnerBusy != null || _acting
                          ? null
                          : () => unawaited(_pushUpdates()),
                    ),
                ],
              ),
            ),
          if (_canManage && (isOpen || pull.state == 'closed'))
            Padding(
              padding: EdgeInsets.only(left: 21 * k),
              child: Wrap(
                spacing: 6 * k,
                runSpacing: 6 * k,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (isOpen && draft)
                    TapButton(
                      label: '转为正式 PR',
                      small: true,
                      primary: true,
                      busy: _acting,
                      onPressed: _acting ? null : () => unawaited(_patchPull({'draft': false, 'number': pull.number})),
                    ),
                  if (isOpen && !draft)
                    TapButton(
                      label: '合并 PR…',
                      icon: TapIcon.gitMerge,
                      iconSize: 13 * k,
                      small: true,
                      on: _merging,
                      onPressed: _acting
                          ? null
                          : () => setState(() {
                              _merging = !_merging;
                              _editing = false;
                              _closing = false;
                              _actionError = '';
                            }),
                    ),
                  if (pull.state == 'closed')
                    TapButton(
                      label: '重新开启 PR',
                      small: true,
                      busy: _acting,
                      onPressed: _acting ? null : () => unawaited(_changeState('reopen')),
                    ),
                  Semantics(
                    container: true,
                    button: true,
                    expanded: _editing,
                    label: '编辑 PR',
                    onTap: _acting
                        ? null
                        : () {
                            if (_editing) {
                              setState(() => _editing = false);
                            } else {
                              _startEdit();
                            }
                          },
                    excludeSemantics: true,
                    child: TapButton(
                      label: '编辑',
                      icon: TapIcon.pencil,
                      iconSize: 12.5 * k,
                      small: true,
                      on: _editing,
                      onPressed: _acting
                          ? null
                          : () {
                              if (_editing) {
                                setState(() => _editing = false);
                              } else {
                                _startEdit();
                              }
                            },
                    ),
                  ),
                  if (isOpen && !draft)
                    TapTextButton(
                      label: '转为草稿',
                      size: 11.1429,
                      height: 28 * k,
                      onPressed: _acting ? null : () => unawaited(_patchPull({'draft': true, 'number': pull.number})),
                    ),
                  if (isOpen)
                    TapTextButton(
                      label: '关闭 PR…',
                      size: 11.1429,
                      height: 28 * k,
                      color: c.destructive,
                      onPressed: _acting
                          ? null
                          : () => setState(() {
                              _closing = !_closing;
                              _merging = false;
                              _editing = false;
                              _actionError = '';
                            }),
                    ),
                ],
              ),
            ),
          if (_editing && _canManage)
            Container(
              padding: EdgeInsets.all(10 * k),
              decoration: BoxDecoration(
                color: c.surface,
                border: Border.all(color: c.border, width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
              ),
              child: ValueListenableBuilder<TextEditingValue>(
                valueListenable: _editTitle,
                builder: (context, titleVal, _) => Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 6 * k,
                  children: [
                    NoteField(
                      controller: _editTitle,
                      label: '编辑 PR 标题',
                      placeholder: 'PR 标题',
                      minHeight: 0,
                      maxLength: 256,
                    ),
                    NoteField(controller: _editBody, label: '编辑 PR 说明', placeholder: 'PR 说明（可留空）', rows: 3),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      spacing: 8 * k,
                      children: [
                        TapTextButton(
                          label: '取消',
                          size: 11.6071,
                          onPressed: _acting ? null : () => setState(() => _editing = false),
                        ),
                        TapButton(
                          label: _acting ? '正在保存…' : '保存 PR',
                          small: true,
                          primary: true,
                          busy: _acting,
                          onPressed: _acting || titleVal.text.trim().isEmpty
                              ? null
                              : () => unawaited(
                                  _patchPull({
                                    'title': _editTitle.text.trim(),
                                    'body': _editBody.text,
                                    'number': pull.number,
                                  }),
                                ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          if (_merging && _canManage && isOpen && !draft)
            Container(
              padding: EdgeInsets.all(10 * k),
              decoration: BoxDecoration(
                color: c.surface,
                border: Border.all(color: c.border, width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 8 * k,
                children: [
                  RadioKeys(
                    count: _mergeMethods.length,
                    selected: _mergeMethods.indexWhere((m) => m.$1 == _mergeMethod),
                    onSelect: (index) => setState(() => _mergeMethod = _mergeMethods[index].$1),
                    child: Semantics(
                      label: '合并方式',
                      explicitChildNodes: true,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        spacing: 4 * k,
                        children: [
                          for (final method in _mergeMethods)
                            _MergeMethodOption(
                              label: method.$2,
                              selected: _mergeMethod == method.$1,
                              dark: dark,
                              onTap: () => setState(() => _mergeMethod = method.$1),
                            ),
                        ],
                      ),
                    ),
                  ),
                  GitCheck(
                    value: _deleteBranch,
                    label: '合并后删除远程分支',
                    onChanged: (v) => setState(() => _deleteBranch = v),
                  ),
                  if (ahead > 0)
                    Text(
                      '本地尚有未推送的提交，请先点击上方「推送更新」再合并 PR。',
                      style: TapText.sans(11.1429, height: 16.7143, color: c.destructive),
                    ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    spacing: 8 * k,
                    children: [
                      TapTextButton(
                        label: '取消',
                        size: 11.6071,
                        onPressed: _acting ? null : () => setState(() => _merging = false),
                      ),
                      if (_acting)
                        const TapButton(label: '正在合并…', small: true, busy: true, onPressed: null)
                      else if (ahead > 0)
                        const TapButton(label: '确认合并 PR', small: true, onPressed: null)
                      else
                        DangerButton(
                          label: '确认合并 PR',
                          armKey: ('merge-pr', pull.number, _mergeMethod),
                          onPressed: () => unawaited(_mergePull()),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          if (_closing && _canManage && isOpen)
            Container(
              padding: EdgeInsets.all(10 * k),
              decoration: BoxDecoration(
                color: c.surface,
                border: Border.all(color: mix(c.destructive, 0.35, c.border), width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 8 * k,
                children: [
                  Text(
                    '确认关闭 PR #${pull.number}？关闭后仍可重新开启。',
                    style: TapText.sans(11.6071, height: 17.4107, color: c.fg2),
                  ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    spacing: 8 * k,
                    children: [
                      TapTextButton(
                        label: '取消',
                        size: 11.6071,
                        onPressed: _acting ? null : () => setState(() => _closing = false),
                      ),
                      if (_acting)
                        const TapButton(label: '正在关闭…', small: true, busy: true, onPressed: null)
                      else
                        DangerButton(
                          label: '确认关闭 PR',
                          armKey: ('close-pr', pull.number),
                          onPressed: () => unawaited(_changeState('close')),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          if (_actionError.isNotEmpty)
            Semantics(
              liveRegion: true,
              child: Text(_actionError, style: TapText.sans(11.1429, height: 16.7143, color: c.destructive)),
            ),
          Checks(
            checks: pull.checks,
            onLink: widget.onLink,
            space: widget.space,
            session: widget.session,
            onFillComposer: widget.readOnly ? null : widget.onFillComposer,
            now: widget.now,
          ),
        ],
      ),
    );
  }
}

class _MergeMethodOption extends StatelessWidget {
  const _MergeMethodOption({required this.label, required this.selected, required this.dark, required this.onTap});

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
            builder: (context, part) => Container(
              constraints: BoxConstraints(minHeight: (touch ? 34 : 28) * k),
              padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 4 * k),
              decoration: BoxDecoration(
                color: selected ? c.brandSoft : c.bg,
                border: Border.all(color: selected ? mix(c.brand, 0.55, c.border) : c.border, width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              child: Row(
                spacing: 8 * k,
                children: [
                  TapIconView(
                    selected ? TapIcon.circleCheck : TapIcon.circle,
                    size: 13 * k,
                    color: selected ? c.brand : c.mutedFg,
                  ),
                  Expanded(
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

/// 「Git」頂部的 PR 列（`.pull-strip`）：上下 8、左右 12，底下一條線。
class PullStrip extends StatefulWidget {
  const PullStrip({
    super.key,
    required this.info,
    required this.status,
    required this.runner,
    required this.onReload,
    required this.onLink,
    this.openCreateToken = 0,
    this.onConsumeCreateToken,
    this.onFillComposer,
    this.readOnly = false,
    this.now,
  });

  final PullInfo? info;
  final GitStatus status;
  final GitRunner runner;
  final VoidCallback onReload;
  final ValueChanged<String> onLink;

  /// 從「改动」等處點擊「建立 PR…」跳轉過來時遞增，自動展開建立表單。
  final int openCreateToken;
  final VoidCallback? onConsumeCreateToken;
  final ValueChanged<String>? onFillComposer;
  final bool readOnly;
  final DateTime? now;

  @override
  State<PullStrip> createState() => _PullStripState();
}

/// 未提交的 PR 建立表單草稿（依「會話\n分支」暫存於記憶體，切換右側欄分頁不遺失）。
typedef _PullDraft = ({String title, String body, bool draft, String base, bool titleEdited, bool bodyEdited});
final _pullDrafts = <String, _PullDraft>{};

/// 測試用：清空暫存的 PR 建立表單草稿。
@visibleForTesting
void clearPullDrafts() => _pullDrafts.clear();

class _PullStripState extends State<PullStrip> {
  /// 「建立 PR…」的表單（標題、說明、先建成草稿、目標基礎分支）；沒在寫是 null。
  TextEditingController? _title;
  final _body = TextEditingController();
  var _draft = false;
  var _selectedBase = '';
  List<String> _bases = const [];
  var _titleEdited = false;
  var _bodyEdited = false;
  var _updatingFromPrefill = false;
  var _prefillSeq = 0;
  var _handledCreateToken = 0;
  var _error = '';

  bool get _prManage => widget.runner.space.capabilities['prManage'] == true;

  String? get _draftKey {
    final branch = widget.info?.branch ?? widget.status.branch;
    if (branch == null || branch.isEmpty) return null;
    return '${widget.runner.session}\n$branch';
  }

  bool get _hasUnhandledCreateToken => widget.openCreateToken > 0 && widget.openCreateToken != _handledCreateToken;

  @override
  void initState() {
    super.initState();
    _body.addListener(_onBodyChanged);
    _restoreDraft();
    if (_hasUnhandledCreateToken) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _maybeAutoOpenCreate();
      });
    }
  }

  @override
  void didUpdateWidget(PullStrip old) {
    super.didUpdateWidget(old);
    if (old.runner.session != widget.runner.session) {
      _handledCreateToken = 0;
    }
    if (old.info?.branch != widget.info?.branch ||
        old.status.branch != widget.status.branch ||
        old.runner.session != widget.runner.session) {
      if (_title == null) _restoreDraft();
    }
    if (widget.info?.pr != null && widget.info!.pr!.state == 'open') {
      final key = _draftKey;
      if (key != null) _pullDrafts.remove(key);
    }
    if (widget.openCreateToken <= 0) {
      _handledCreateToken = 0;
    } else if (_hasUnhandledCreateToken && widget.info != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _maybeAutoOpenCreate();
      });
    }
  }

  void _maybeAutoOpenCreate() {
    final info = widget.info;
    if (info == null || !_hasUnhandledCreateToken) return;
    _handledCreateToken = widget.openCreateToken;
    widget.onConsumeCreateToken?.call();
    if (!info.available || _title != null || widget.readOnly) return;
    final feature = (info.branch ?? '').isNotEmpty && (info.base ?? '').isNotEmpty && info.branch != info.base;
    if (!feature) return;
    if (info.pr != null && info.pr!.state == 'open') return;
    _open(info.branch ?? '');
  }

  @override
  void dispose() {
    _body.removeListener(_onBodyChanged);
    _title?.dispose();
    _body.dispose();
    super.dispose();
  }

  void _restoreDraft() {
    if (widget.info?.pr?.state == 'open') return;
    final key = _draftKey;
    if (key == null) return;
    final saved = _pullDrafts[key];
    if (saved == null) return;
    _updatingFromPrefill = true;
    _title = TextEditingController(text: saved.title)..addListener(_onTitleChanged);
    _body.text = saved.body;
    _draft = saved.draft;
    _selectedBase = saved.base;
    _titleEdited = saved.titleEdited;
    _bodyEdited = saved.bodyEdited;
    _updatingFromPrefill = false;
    if (_prManage) {
      unawaited(_loadPrefill(_selectedBase.isEmpty ? null : _selectedBase));
    }
  }

  void _onTitleChanged() {
    if (!_updatingFromPrefill) _titleEdited = true;
    _persistDraft();
    if (mounted) setState(() {});
  }

  void _onBodyChanged() {
    if (!_updatingFromPrefill) _bodyEdited = true;
    _persistDraft();
  }

  void _persistDraft() {
    final title = _title;
    final key = _draftKey;
    if (title == null || key == null) return;
    _pullDrafts[key] = (
      title: title.text,
      body: _body.text,
      draft: _draft,
      base: _selectedBase,
      titleEdited: _titleEdited,
      bodyEdited: _bodyEdited,
    );
  }

  Future<void> _loadPrefill(String? requestedBase) async {
    if (!_prManage) return;
    final seq = ++_prefillSeq;
    final query = requestedBase != null && requestedBase.isNotEmpty
        ? '?base=${Uri.encodeQueryComponent(requestedBase)}'
        : '';
    try {
      final json = await gitGet<Map<String, dynamic>>(
        widget.runner.space,
        '${gitBase(widget.runner.session)}/pr/prefill$query',
      );
      if (!mounted || seq != _prefillSeq || _title == null) return;
      final prefill = PullPrefill.fromJson(json);
      _updatingFromPrefill = true;
      try {
        if (!_titleEdited && prefill.title.isNotEmpty) {
          _title!.value = TextEditingValue(
            text: prefill.title,
            selection: TextSelection.collapsed(offset: prefill.title.length),
          );
        }
        if (!_bodyEdited) {
          _body.text = prefill.body;
        }
      } finally {
        _updatingFromPrefill = false;
      }
      setState(() {
        _selectedBase = prefill.base.isNotEmpty ? prefill.base : _selectedBase;
        _bases = prefill.bases.isNotEmpty
            ? prefill.bases
            : (_selectedBase.isNotEmpty ? [_selectedBase] : const <String>[]);
      });
      _persistDraft();
    } catch (_) {
      // 預填失敗時維持使用者目前欄位與預設 base，不阻擋建立 PR。
    }
  }

  void _open(String branch) {
    final key = _draftKey;
    final saved = key == null ? null : _pullDrafts[key];
    final initialBase = saved?.base.isNotEmpty == true
        ? saved!.base
        : (widget.info?.defaultBase ?? widget.info?.base ?? '');
    _updatingFromPrefill = true;
    _title?.dispose();
    _title = TextEditingController(text: saved?.title ?? (_prManage ? '' : branch))..addListener(_onTitleChanged);
    _body.text = saved?.body ?? '';
    _draft = saved?.draft ?? false;
    _selectedBase = initialBase;
    _bases = initialBase.isNotEmpty ? [initialBase] : const [];
    _titleEdited = saved?.titleEdited ?? false;
    _bodyEdited = saved?.bodyEdited ?? false;
    _updatingFromPrefill = false;
    setState(() => _error = '');
    _persistDraft();
    if (_prManage) {
      unawaited(_loadPrefill(initialBase.isEmpty ? null : initialBase));
    }
  }

  void _onBaseChanged(String nextBase) {
    if (nextBase == _selectedBase) return;
    setState(() => _selectedBase = nextBase);
    _persistDraft();
    unawaited(_loadPrefill(nextBase));
  }

  void _cancel() => setState(() {
    _prefillSeq++;
    final key = _draftKey;
    if (key != null) _pullDrafts.remove(key);
    _title?.dispose();
    _title = null;
    _updatingFromPrefill = true;
    _body.clear();
    _updatingFromPrefill = false;
    _draft = false;
    _selectedBase = '';
    _bases = const [];
    _titleEdited = false;
    _bodyEdited = false;
    _error = '';
  });

  Future<void> _create() async {
    final title = _title?.text.trim() ?? '';
    if (title.isEmpty) return;
    setState(() => _error = '');
    try {
      final payload = <String, Object?>{
        'title': _title!.text,
        'body': _body.text,
        'draft': _draft,
        if (_prManage && _selectedBase.isNotEmpty) 'base': _selectedBase,
      };
      final done = await widget.runner.run('createPull', payload, '建立 PR');
      if (!mounted) return;
      showGitNotice(context, done.message);
      _cancel();
      widget.onReload();
    } catch (failure) {
      if (mounted) setState(() => _error = '$failure');
    }
  }

  Widget _buildCreateForm(BuildContext context, PullInfo info) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final title = _title!;
    final busy = widget.runner.busy != null;
    final status = widget.status;
    final targetBase = _selectedBase.isNotEmpty ? _selectedBase : (info.defaultBase ?? info.base ?? '');
    final style = TapText.sans(11.6071, height: 17.4107, color: c.fg2);
    final code = TapText.mono(11.1429, height: 17.4107, color: c.fg2);
    final baseChoices = <String>[
      if (targetBase.isNotEmpty) targetBase,
      for (final b in _bases)
        if (b != targetBase) b,
    ];
    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 4 * k,
        children: [
          if (_prManage && baseChoices.isNotEmpty)
            Row(
              spacing: 8 * k,
              children: [
                Text('目标分支', style: style),
                Expanded(
                  child: TapSelect<String>(
                    label: 'PR 目标分支',
                    value: targetBase,
                    fill: true,
                    options: [for (final b in baseChoices) (b, b)],
                    onChanged: busy ? null : _onBaseChanged,
                  ),
                ),
              ],
            )
          else
            Text.rich(
              TextSpan(
                children: [
                  const TextSpan(text: '把 '),
                  TextSpan(text: info.branch, style: code),
                  const TextSpan(text: ' 合进 '),
                  TextSpan(text: targetBase, style: code),
                  if (status.upstream == null || status.ahead > 0) const TextSpan(text: '（先推送）'),
                ],
              ),
              style: style,
            ),
          if (_prManage && (status.upstream == null || status.ahead > 0))
            Text('尚未推送的本地提交将在建立 PR 时一并推送。', style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg)),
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

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final info = widget.info;
    if (info == null) return const SizedBox.shrink();
    final baseBranch = info.defaultBase ?? info.base;
    final feature = (info.branch ?? '').isNotEmpty && (baseBranch ?? '').isNotEmpty && info.branch != baseBranch;
    final style = TapText.sans(11.6071, height: 17.4107, color: c.fg2);
    final code = TapText.mono(11.1429, height: 17.4107, color: c.fg2);
    Widget strip(Widget child) => Semantics(
      container: true,
      explicitChildNodes: true,
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 8 * k),
        decoration: BoxDecoration(
          border: Border(
            bottom: BorderSide(color: c.border, width: 1 * k),
          ),
        ),
        child: child,
      ),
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
    if (info.pr case final pull?) {
      final canCreateAnother =
          _prManage && !widget.readOnly && feature && (pull.state == 'merged' || pull.state == 'closed');
      return strip(
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8 * k,
          children: [
            PullCard(
              pull: pull,
              info: info,
              space: widget.runner.space,
              session: widget.runner.session,
              runner: widget.runner,
              onReload: widget.onReload,
              onLink: widget.onLink,
              onFillComposer: widget.onFillComposer,
              readOnly: widget.readOnly,
              now: widget.now,
            ),
            if (canCreateAnother)
              if (_title != null) ...[
                Container(height: k, color: c.border),
                _buildCreateForm(context, info),
              ] else
                Align(
                  alignment: Alignment.centerLeft,
                  child: TapButton(
                    label: '建立新 PR…',
                    icon: TapIcon.gitPullRequest,
                    iconSize: 13 * k,
                    small: true,
                    onPressed: () => _open(info.branch ?? ''),
                  ),
                ),
          ],
        ),
      );
    }
    if (!feature) {
      return info.checks.isEmpty && !info.waitingForRuns
          ? const SizedBox.shrink()
          : strip(
              ActionsSection(
                info: info,
                onLink: widget.onLink,
                space: widget.runner.space,
                session: widget.runner.session,
                onFillComposer: widget.readOnly ? null : widget.onFillComposer,
                now: widget.now,
              ),
            );
    }
    if (_title != null) {
      return strip(_buildCreateForm(context, info));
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
              if (!widget.readOnly) ...[
                SizedBox(width: 6 * k),
                TapButton(label: '建立 PR…', small: true, onPressed: () => _open(info.branch ?? '')),
              ],
            ],
          ),
          if (info.checks.isNotEmpty || info.waitingForRuns)
            ActionsSection(
              info: info,
              onLink: widget.onLink,
              space: widget.runner.space,
              session: widget.runner.session,
              onFillComposer: widget.readOnly ? null : widget.onFillComposer,
              now: widget.now,
            ),
        ],
      ),
    );
  }
}

/// 交付卡上的「PR 与 CI」（`.result-section`）：標題旁「在 Git 里看」；有 PR 寫 PR，沒有時是最新提交的 CI。gh 用不了、
/// 沒有 PR 也沒有 CI 時不畫。
class PullSection extends StatelessWidget {
  const PullSection({
    super.key,
    required this.info,
    required this.onOpenGit,
    required this.onLink,
    required this.head,
    this.space,
    this.session,
    this.onReload,
    this.onFillComposer,
    this.readOnly = false,
  });

  final PullInfo? info;
  final VoidCallback onOpenGit;
  final ValueChanged<String> onLink;
  final ServerSpace? space;
  final String? session;
  final VoidCallback? onReload;
  final ValueChanged<String>? onFillComposer;
  final bool readOnly;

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
          PullCard(
            pull: pull,
            info: info,
            space: space,
            session: session,
            onReload: onReload,
            onLink: onLink,
            onFillComposer: readOnly ? null : onFillComposer,
            readOnly: readOnly,
          )
        else
          ActionsSection(
            info: info,
            onLink: onLink,
            initiallyExpanded: false,
            space: space,
            session: session,
            onFillComposer: readOnly ? null : onFillComposer,
          ),
      ],
    );
  }
}
