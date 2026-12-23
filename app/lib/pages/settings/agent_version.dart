// 版本與更新（web/src/AgentVersion.tsx 的 VersionSection、ReleaseNotesPage、ReleaseEntry）：裝著哪一版、這個頻道最新是
// 哪一版（有沒有新版本），中間每一版更新了什麼；「更新到 …」在執行機器上跑它自己的更新命令（在背景跑，做完寫前後的
// 版本）。樣式照 agents.css 的「版本」那一段；數字照 app/tool/spec/agent-sub3.mjs 的 version、notes 情境量的。寫字的規則在
// lib/logic/agent_release.dart。
// 跟網頁端不一樣的：App 還沒有打開網址的功能，「完整的更新说明」點了把網址放進剪貼簿；滑過的提示（title）沒有。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../logic/agent_release.dart';
import '../../platform/open_url.dart';
import '../../state/workspace.dart' show ServerSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx, lineStrut;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import 'agent_bits.dart';
import 'agent_scope.dart';
import 'parts.dart';

AgentStatus? _statusOf(AgentScope scope) => scope.status == null ? null : AgentStatus.fromJson(scope.status!);
AgentRelease? _releaseOf(AgentScope scope) => scope.release == null ? null : AgentRelease.fromJson(scope.release!);

/// 總覽上的版本那一格（裝著的版本、有沒有新版本、更新、對話解析那一行）。自己帶上外距（上面 22）。
class VersionSection extends StatefulWidget {
  const VersionSection({super.key, required this.scope, required this.onNotes, this.onParser});

  final AgentScope scope;

  /// 打開「更新说明」那一頁。
  final VoidCallback onNotes;

  /// 打開這個 CLI 的「对话解析」；讀不到紀錄的 CLI 是 null。
  final VoidCallback? onParser;

  @override
  State<VersionSection> createState() => _VersionSectionState();
}

class _VersionSectionState extends State<VersionSection> {
  AgentScope get scope => widget.scope;

  /// 按了「更新」還沒回來。
  var _updating = false;
  String? _updateError;

  /// 按了「重新检查」：重新上網查新版本、重讀狀態。
  var _rechecking = false;
  var _refetching = false;

  /// 更新在跑時每 1.5 秒問一次狀態（舊後端降級；支援 wsAgentJobs 時改由事件連線推送）。
  Timer? _poll;
  ServerSpace? _watchedSpace;

  /// 上一次看到的更新做完的時刻：變了就重查裝著的版本（後端照程序檔的修改時間重讀）。
  int? _finished;

  @override
  void initState() {
    super.initState();
    _finished = _statusOf(scope)?.update?.finishedAt;
    scope.addListener(_changed);
    _changed();
  }

  @override
  void didUpdateWidget(VersionSection old) {
    super.didUpdateWidget(old);
    if (old.scope != scope) {
      old.scope.removeListener(_changed);
      _unsubscribeJobs();
      scope.addListener(_changed);
      _changed();
    }
  }

  @override
  void dispose() {
    scope.removeListener(_changed);
    _unsubscribeJobs();
    _poll?.cancel();
    super.dispose();
  }

  void _subscribeJobs(ServerSpace space) {
    if (_watchedSpace == space) return;
    _unsubscribeJobs();
    _watchedSpace = space;
    space.listen(_onJobEvent);
    space.onReady(_resubscribeJobs);
    space.send(const {'type': 'agent-jobs', 'on': true});
  }

  void _resubscribeJobs() {
    _watchedSpace?.send(const {'type': 'agent-jobs', 'on': true});
  }

  void _unsubscribeJobs() {
    final space = _watchedSpace;
    if (space == null) return;
    _watchedSpace = null;
    space.unlisten(_onJobEvent);
    space.offReady(_resubscribeJobs);
    space.send(const {'type': 'agent-jobs', 'on': false});
  }

  void _onJobEvent(Map<String, dynamic> message) {
    if (!mounted || message['type'] != 'agent-jobs' || message['jobs'] is! Map) return;
    final jobs = message['jobs'] as Map;
    final raw = jobs[scope.id];
    if (raw is! Map) return;
    final jobJson = raw.cast<String, dynamic>();
    final current = scope.status;
    if (current != null) {
      scope.setStatus({...current, 'update': jobJson});
    }
    if (jobJson['running'] != true) {
      _unsubscribeJobs();
      unawaited(scope.loadStatus());
    }
  }

  void _changed() {
    final job = _statusOf(scope)?.update;
    final space = scope.space;
    if (job?.running ?? false) {
      if (space != null && space.wsAgentJobs) {
        _poll?.cancel();
        _poll = null;
        _subscribeJobs(space);
      } else {
        _poll ??= Timer.periodic(const Duration(milliseconds: 1500), (_) => unawaited(scope.loadStatus()));
      }
    } else {
      _unsubscribeJobs();
      _poll?.cancel();
      _poll = null;
    }
    final finished = job?.finishedAt;
    if (finished != _finished) {
      _finished = finished;
      if (finished != null) unawaited(scope.loadRelease());
    }
  }

  Future<void> _update() async {
    setState(() {
      _updating = true;
      _updateError = null;
    });
    try {
      scope.setStatus(await scope.api.post<Map<String, dynamic>>('${scope.path}/update'));
    } on Object catch (error) {
      _updateError = '$error';
    }
    if (mounted) setState(() => _updating = false);
  }

  Future<void> _recheck() async {
    setState(() {
      _rechecking = true;
      _refetching = true;
    });
    unawaited(
      scope.loadStatus().whenComplete(() {
        if (mounted) setState(() => _refetching = false);
      }),
    );
    await scope.loadRelease(refresh: true);
    if (mounted) setState(() => _rechecking = false);
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final status = _statusOf(scope);
    final release = _releaseOf(scope);
    // 後端查得了新版本（`/agents/{id}/release`）；查不了時只有裝著的版本與「更新」。
    final releases = scope.can('agentRelease') && scope.agent.available;
    final job = status?.update;
    final running = (job?.running ?? false) || _updating;
    final current = release?.current ?? status?.version;
    final latest = release?.latest;
    final newer = release?.hasNewer ?? false;
    final updatable = status?.updatable ?? false;
    final checking = (releases && release == null && scope.releaseError == null) || _rechecking;
    final error = release?.error ?? scope.releaseError;
    final parser = status?.parser;
    final state = versionState(release: release, checking: checking, error: error);
    final strong = uMono(
      15,
      weight: FontWeight.w600,
      color: c.fg,
    ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
    Widget sub(String text, Color color, {TapIcon? icon, bool spin = false}) => IconLine(
      text: text,
      icon: icon,
      spin: spin,
      iconSize: 13,
      gap: 5,
      shrink: true,
      style: uSans(12.5, color: color),
    );

    final text = Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 8 * k,
      runSpacing: 4 * k,
      children: [
        if (current != null) Text(current, style: strong) else Text('读不出装着的版本', style: uSans(12.5, color: c.mutedFg)),
        ...switch (state) {
          VersionState.newer => [
            TapIconView(TapIcon.arrowRight, size: 14 * k, color: c.mutedFg),
            Text(latest!, style: strong),
            const UpdateBadge('有新版本'),
          ],
          VersionState.checking => [sub('正在查最新版本…', c.mutedFg, spin: true)],
          VersionState.latest => [sub(latestText(release?.channel), c.success, icon: TapIcon.circleCheck)],
          VersionState.failed => [sub('查不到最新版本', c.warning, icon: TapIcon.circleAlert)],
          VersionState.none => const <Widget>[],
        },
      ],
    );
    final actions = Wrap(
      spacing: 8 * k,
      runSpacing: 8 * k,
      children: [
        if (updatable && (newer || latest == null))
          TapButton(
            label: running
                ? '正在更新…'
                : newer
                ? '更新到 $latest'
                : '更新',
            icon: TapIcon.download,
            iconSize: 15,
            gap: 6,
            primary: newer,
            spin: running,
            onPressed: running ? null : _update,
          ),
        TapButton(
          label: '重新检查',
          icon: TapIcon.refreshCw,
          iconSize: 15,
          gap: 6,
          spin: checking || _refetching,
          onPressed: checking || running || _refetching ? null : _recheck,
        ),
      ],
    );
    final notes = release?.notes ?? const <ReleaseNote>[];

    return Padding(
      padding: EdgeInsets.only(top: 22 * k),
      child: SettingsSection(
        title: '版本',
        card: false,
        children: [
          AgentBox(
            borderColor: newer ? mix(c.brand, 0.45, c.border) : null,
            children: [
              // `.agent-version-line`：版本與按鈕放得下時同一行、兩端對齊，放不下時按鈕換到下一行。
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 12 * k,
                runSpacing: 10 * k,
                children: [text, actions],
              ),
              if (parser != null)
                Padding(
                  padding: EdgeInsets.only(top: 8 * k),
                  child: _ParserLine(parser: parser, onTap: widget.onParser),
                ),
              if (error != null && !checking)
                Padding(
                  padding: EdgeInsets.only(top: 8 * k),
                  child: Text(error, style: uSans(12, color: c.mutedFg)),
                ),
              if (!running && job?.ok == true)
                Padding(
                  padding: EdgeInsets.only(top: 10 * k),
                  child: OkNote(updatedText(job!)),
                ),
              if (!running && job?.ok == false)
                Padding(
                  padding: EdgeInsets.only(top: 10 * k),
                  child: FailedOutput(
                    summary: '更新失败，展开查看输出',
                    output: (job!.output ?? '').isEmpty ? '无输出' : job.output!,
                  ),
                ),
              if (_updateError != null)
                Padding(
                  padding: EdgeInsets.only(top: 10 * k),
                  child: FailedLine(_updateError!),
                ),
              if (newer && notes.isNotEmpty)
                _NotesLink(versions: notes.length, items: release!.itemCount, onTap: widget.onNotes)
              else if (release?.url != null)
                _VersionFoot(url: release!.url!, checkedAt: release.checkedAt),
            ],
          ),
        ],
      ),
    );
  }
}

/// 清單與版本那一行的「可更新到 …」「有新版本」（`.agent-update-badge`）。
class UpdateBadge extends StatelessWidget {
  const UpdateBadge(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      height: 18 * k,
      padding: EdgeInsets.symmetric(horizontal: 7 * k),
      decoration: BoxDecoration(color: c.brandSoft, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
      // 只佔字的寬（放在會換行的一列裡）。
      child: Center(
        widthFactor: 1,
        child: Text(
          text,
          maxLines: 1,
          softWrap: false,
          style: TapText.sans(11 * 13 / 14, height: 18 * k, weight: FontWeight.w500, color: c.brand),
        ),
      ),
    );
  }
}

/// 對話解析的版本（`.agent-parser`）：說明灰一行短的字（點了進「对话解析」那一頁），裝的 CLI 比核對過的新時換成提醒色與
/// 圖示。
class _ParserLine extends StatelessWidget {
  const _ParserLine({required this.parser, required this.onTap});

  final AgentParser parser;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final color = parser.newer ? c.warning : c.mutedFg;
    final line = parserLine(parser);
    return Align(
      alignment: Alignment.centerLeft,
      child: FocusTap(
        onTap: onTap,
        unit: k,
        child: Semantics(
          container: true,
          button: true,
          enabled: onTap != null,
          label: line,
          excludeSemantics: true,
          onTap: onTap,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: Padding(
              padding: EdgeInsets.symmetric(vertical: 2 * k),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 6 * k,
                children: [
                  TapIconView(
                    parser.newer ? TapIcon.circleAlert : TapIcon.messageSquareText,
                    size: 13 * k,
                    color: color,
                  ),
                  Flexible(
                    child: Text(line, style: uSans(12, color: color)),
                  ),
                  if (onTap != null) TapIconView(TapIcon.chevronRight, size: 13 * k, color: color),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 版本那一格裡的「这几版更新了什么 ›」（`.agent-version-notes`）：上面隔 12、一條線，再隔 10。
class _NotesLink extends StatelessWidget {
  const _NotesLink({required this.versions, required this.items, required this.onTap});

  final int versions;
  final int items;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final count = '$versions 版 · $items 条';
    // 上面隔的 12 是外距，不在按鈕裡：鍵盤的外框（方角）從那條線起畫。
    return Padding(
      padding: EdgeInsets.only(top: 12 * k),
      child: FocusTap(
        onTap: onTap,
        unit: k,
        child: Semantics(
          container: true,
          button: true,
          label: '这几版更新了什么，$count',
          excludeSemantics: true,
          onTap: onTap,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: Container(
              padding: EdgeInsets.only(top: 10 * k),
              decoration: BoxDecoration(
                border: Border(
                  top: BorderSide(color: c.border, width: k),
                ),
              ),
              child: Row(
                spacing: 8 * k,
                children: [
                  Expanded(
                    child: Text.rich(
                      TextSpan(
                        children: [
                          const TextSpan(text: '这几版更新了什么'),
                          WidgetSpan(child: SizedBox(width: 8 * k)),
                          TextSpan(
                            text: count,
                            style: uSans(12, color: c.mutedFg),
                          ),
                        ],
                      ),
                      style: uSans(13, color: c.brand),
                      strutStyle: lineStrut(13 * 13 / 14, 1.5),
                    ),
                  ),
                  // 箭頭的筆畫右緣落在內距上（`margin-right: -6px`）。
                  Transform.translate(
                    offset: Offset(6 * k, 0),
                    child: Opacity(
                      opacity: 0.7,
                      child: TapIconView(TapIcon.chevronRight, size: 16 * k, color: c.brand),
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

/// 最下面一行（`.agent-version-foot`）：完整的更新說明、什麼時候查的。上面隔 10。
class _VersionFoot extends StatelessWidget {
  const _VersionFoot({required this.url, required this.checkedAt});

  final String url;
  final int? checkedAt;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    // 交給系統打開（網頁端是新分頁）；打不開時複製網址。
    void open() => openUrl(context, url);

    return Padding(
      padding: EdgeInsets.only(top: 10 * k),
      child: Wrap(
        spacing: 12 * k,
        runSpacing: 4 * k,
        children: [
          FocusTap(
            onTap: open,
            unit: k,
            space: false,
            child: Semantics(
              container: true,
              link: true,
              label: '完整的更新说明',
              excludeSemantics: true,
              onTap: open,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: open,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 3 * k,
                  children: [
                    Text('完整的更新说明', style: uSans(11.5, color: c.brand)),
                    TapIconView(TapIcon.externalLink, size: 12 * k, color: c.brand),
                  ],
                ),
              ),
            ),
          ),
          if (checkedAt != null) Text('查于 ${checkedTime(checkedAt!)}', style: uSans(11.5, color: c.mutedFg)),
        ],
      ),
    );
  }
}

/// 「更新说明」那一頁：裝著的之後到最新的每一版更新了什麼（第一版展開），連到完整的更新說明。
class ReleaseNotesPage extends StatelessWidget {
  const ReleaseNotesPage({super.key, required this.scope});

  final AgentScope scope;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: scope,
    builder: (context, _) {
      final c = TapTheme.colorsOf(context);
      final k = cssPx(context);
      final release = _releaseOf(scope);
      if (release == null && scope.releaseError == null && scope.releaseLoading) {
        return const LoadingLine('正在查最新版本…');
      }
      final more = uSans(12, color: c.mutedFg);
      final listed = (release?.hasNewer ?? false) && release!.notes.isNotEmpty;
      final foot = release?.url != null;
      return AgentBox(
        children: [
          if (listed) ...[
            for (final (index, note) in release.notes.indexed)
              _ReleaseEntry(key: ValueKey(note.version), note: note, open: index == 0),
            if (release.more > 0)
              Padding(
                // `.release-more { margin: 2px 0 6px }`；底下的 6 跟最下面一行的 10 疊在一起。
                padding: EdgeInsets.only(top: 2 * k, bottom: foot ? 0 : 6 * k),
                child: Text('更早还有 ${release.more} 版，见完整的更新说明', style: more),
              ),
          ] else
            Padding(
              padding: EdgeInsets.only(top: 2 * k, bottom: foot ? 0 : 6 * k),
              child: Text(notesEmptyText(release ?? AgentRelease(error: scope.releaseError)), style: more),
            ),
          if (foot) _VersionFoot(url: release!.url!, checkedAt: release.checkedAt),
        ],
      );
    },
  );
}

/// 一版的更新說明（`details.release-entry`）：先露出幾條，可以展開其餘的；沒列的寫個數。
class _ReleaseEntry extends StatefulWidget {
  const _ReleaseEntry({super.key, required this.note, required this.open});

  final ReleaseNote note;
  final bool open;

  @override
  State<_ReleaseEntry> createState() => _ReleaseEntryState();
}

class _ReleaseEntryState extends State<_ReleaseEntry> {
  late var _open = widget.open;
  var _all = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final note = widget.note;
    final items = _all ? note.items : note.items.take(releaseFirst).toList();
    final date = releaseDate(note.date);
    final small = uSans(11.5, color: c.mutedFg);
    final body = uSans(12.5, line: 1.55, color: c.fg2);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        FocusTap(
          onTap: () => setState(() => _open = !_open),
          unit: k,
          child: Semantics(
            container: true,
            button: true,
            expanded: _open,
            label: [note.version, if (date.isNotEmpty) date, '${note.items.length} 条'].join('，'),
            excludeSemantics: true,
            onTap: () => setState(() => _open = !_open),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => setState(() => _open = !_open),
              child: Padding(
                padding: EdgeInsets.symmetric(vertical: 4 * k),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  spacing: 8 * k,
                  children: [
                    // `summary::before`：▸、▾（0.8em、灰）；打包的字型沒有這兩個字，照樣子畫一個小三角，對著那一行的中間。
                    SizedBox(
                      width: 5 * k,
                      height: 13 * 13 / 14 * 1.5,
                      child: Center(
                        child: CustomPaint(
                          size: Size(5 * k, 6 * k),
                          painter: _Marker(open: _open, color: c.mutedFg),
                        ),
                      ),
                    ),
                    Text(
                      note.version,
                      style: uMono(13, weight: FontWeight.w600, color: c.fg),
                    ),
                    if (date.isNotEmpty) Text(date, style: small),
                    Text('${note.items.length} 条', style: small),
                  ],
                ),
              ),
            ),
          ),
        ),
        if (_open) ...[
          if (items.isNotEmpty)
            Padding(
              padding: EdgeInsets.only(top: 2 * k, bottom: 6 * k),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 3 * k,
                children: [
                  for (final item in items)
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // 圓點（`list-style: disc`）在左邊 22 的內距裡。
                        SizedBox(
                          width: 22 * k,
                          height: body.fontSize! * body.height!,
                          child: Center(
                            child: Container(
                              width: 4.5 * k,
                              height: 4.5 * k,
                              decoration: BoxDecoration(color: c.fg2, shape: BoxShape.circle),
                            ),
                          ),
                        ),
                        Expanded(
                          child: Text.rich(
                            TextSpan(
                              children: [
                                for (final part in withCode(item))
                                  if (part.code)
                                    WidgetSpan(
                                      alignment: PlaceholderAlignment.baseline,
                                      baseline: TextBaseline.alphabetic,
                                      child: Container(
                                        padding: EdgeInsets.symmetric(horizontal: 3 * k),
                                        decoration: BoxDecoration(
                                          color: c.muted,
                                          borderRadius: BorderRadius.circular(4 * k),
                                        ),
                                        child: Text(
                                          part.text,
                                          style: TapText.mono(12.5 * 13 / 14 * 0.92, height: 11 * k, color: c.fg2),
                                        ),
                                      ),
                                    )
                                  else
                                    TextSpan(text: part.text),
                              ],
                            ),
                            style: body,
                            strutStyle: lineStrut(12.5 * 13 / 14, 1.55),
                          ),
                        ),
                      ],
                    ),
                ],
              ),
            ),
          if (note.items.length > releaseFirst && !_all)
            Padding(
              padding: EdgeInsets.only(left: 16 * k, bottom: 4 * k),
              child: Align(
                alignment: Alignment.centerLeft,
                child: TapTextButton(
                  label: '展开其余 ${note.items.length - releaseFirst} 条',
                  size: 12 * 13 / 14,
                  onPressed: () => setState(() => _all = true),
                ),
              ),
            ),
          if (note.hidden > 0)
            Padding(
              padding: EdgeInsets.only(left: 22 * k, top: 2 * k, bottom: 6 * k),
              child: Text('另有 ${note.hidden} 条没列在这里，见完整的更新说明', style: uSans(12, color: c.mutedFg)),
            ),
        ],
      ],
    );
  }
}

/// 展開、收起的小三角（收著朝右、展開朝下）。
class _Marker extends CustomPainter {
  _Marker({required this.open, required this.color});

  final bool open;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final (w, h) = (size.width, size.height);
    final path = Path();
    if (open) {
      path
        ..moveTo(0, h * 0.2)
        ..lineTo(w, h * 0.2)
        ..lineTo(w / 2, h * 0.9);
    } else {
      path
        ..moveTo(w * 0.15, 0)
        ..lineTo(w * 0.85, h / 2)
        ..lineTo(w * 0.15, h);
    }
    canvas.drawPath(path..close(), Paint()..color = color);
  }

  @override
  bool shouldRepaint(_Marker old) => old.open != open || old.color != color;
}
