// worktree 的確認畫面（合併回 base、從 base 同步、刪除），從頂欄「⋯」的 worktree 那三項打開；成功後收起畫面，在上方提示
// 結果（合併完的提示帶「删除 worktree…」）。對應 web/src/WorktreeSheets.tsx 的 WorktreeSheet、MergeBody、SyncBody、
// RemoveBody，樣式照 worktree.css；數字照網頁端手機版量的（app/tool/spec/pages.mjs 的 worktree 情境）。純邏輯在
// lib/logic/worktree.dart。
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../api/api.dart';
import '../api/models.dart';
import '../logic/preview_feedback.dart' show ComposerFeedback;
import '../logic/title.dart';
import '../logic/worktree.dart';
import '../state/session_handles.dart';
import '../state/workspace.dart';
import '../theme/theme.dart';
import '../ui/agent_pages.dart' show DocScroll;
import '../ui/controls.dart';
import '../ui/form.dart' show FormNote, RadioDot, cssPx;
import '../ui/icon.dart';
import '../ui/key_focus.dart';
import '../ui/sheet.dart';
import '../ui/theme_part.dart';
import '../ui/toast.dart';
import '../ui/ui_scale.dart';

String _title(WorktreeKind kind, String base) => switch (kind) {
  WorktreeKind.merge => '合并回 $base',
  WorktreeKind.sync => '从 $base 同步',
  WorktreeKind.remove => '删除 worktree',
};

/// 打開 worktree 的確認畫面。會話不見了、worktree 已經刪掉時不打開。
Future<void> showWorktreeSheet(
  BuildContext context, {
  required Workspace workspace,
  required String sessionId,
  required WorktreeKind kind,
}) async {
  final session = workspace.session(sessionId);
  final worktree = session == null ? null : liveWorktree(session);
  if (worktree == null) return;
  final navigator = Navigator.of(context);
  final base = ModalRoute.of(context);
  // 打開它的那一處（會話畫面）：收起之後的提示畫在它上面的 Overlay。
  final host = context;
  void close() => navigator.popUntil((route) => route == base || route.isFirst);
  await showSheet<void>(
    context,
    title: _title(kind, worktree.base),
    builder: (context) => WorktreeSheet(
      workspace: workspace,
      sessionId: sessionId,
      kind: kind,
      onClose: close,
      onOpenSync: kind == WorktreeKind.merge
          ? () {
              close();
              if (!host.mounted) return;
              unawaited(showWorktreeSheet(host, workspace: workspace, sessionId: sessionId, kind: WorktreeKind.sync));
            }
          : null,
      onDone: (text, {bool removeNext = false}) {
        close();
        if (!host.mounted) return;
        showToast(
          host,
          text,
          success: true,
          duration: const Duration(seconds: 8),
          // 右邊的「×」（WorktreeSheets.tsx 的 `aria-label="关闭提示"`）。
          close: '关闭提示',
          // 合併完接著刪除 worktree。
          action: removeNext
              ? (
                  label: '删除 worktree…',
                  run: () => unawaited(
                    showWorktreeSheet(host, workspace: workspace, sessionId: sessionId, kind: WorktreeKind.remove),
                  ),
                )
              : null,
        );
      },
    ),
  );
}

typedef WorktreeDone = void Function(String text, {bool removeNext});

class WorktreeSheet extends StatefulWidget {
  const WorktreeSheet({
    super.key,
    required this.workspace,
    required this.sessionId,
    required this.kind,
    required this.onClose,
    required this.onDone,
    this.onOpenSync,
  });

  final Workspace workspace;
  final String sessionId;
  final WorktreeKind kind;
  final VoidCallback onClose;
  final WorktreeDone onDone;
  final VoidCallback? onOpenSync;

  @override
  State<WorktreeSheet> createState() => _WorktreeSheetState();
}

class _WorktreeSheetState extends State<WorktreeSheet> {
  WorktreeStatus? _status;
  String? _error;
  String _seen = '';
  var _closed = false;

  Session? get _session => widget.workspace.session(widget.sessionId);

  Api? get _api => widget.workspace.spaceOf(widget.sessionId)?.api;

  String get _path => '/sessions/${Uri.encodeComponent(widget.sessionId)}/worktree';

  @override
  void initState() {
    super.initState();
    _seen = _stamp;
    widget.workspace.addListener(_changed);
    unawaited(_read());
  }

  @override
  void dispose() {
    widget.workspace.removeListener(_changed);
    super.dispose();
  }

  /// 會話的狀態與 CLI 的狀態：變了（CLI 結束、一輪做完，可能剛提交）就重新讀。
  String get _stamp {
    final session = _session;
    return '${session?.status}/${session?.cli?.state}';
  }

  void _changed() {
    if (!mounted || _closed) return;
    final session = _session;
    // 會話不見了、worktree 已經刪掉：畫面自己收起來。
    if (session == null || liveWorktree(session) == null) {
      _closed = true;
      widget.onClose();
      return;
    }
    final stamp = _stamp;
    if (stamp != _seen) {
      _seen = stamp;
      unawaited(_read());
    }
    setState(() {});
  }

  Future<void> _read() async {
    final api = _api;
    if (api == null) return;
    try {
      final json = await api.get<Map<String, dynamic>>(_path);
      if (mounted) {
        setState(() {
          _status = WorktreeStatus.fromJson(json);
          _error = null;
        });
      }
    } on ApiError catch (failure) {
      if (mounted) setState(() => _error = failure.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final session = _session;
    final worktree = session == null ? null : liveWorktree(session);
    final api = _api;
    if (session == null || worktree == null || api == null) return const SizedBox.shrink();
    final status = _status;
    final project = widget.workspace.projects.where((item) => item.id == session.projectId).firstOrNull;
    return DocScroll(
      top: 14,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 18 * k,
          children: [
            _Summary(worktree: worktree, status: status),
            if (worktree.setupState == 'failed')
              _Note(
                warning: true,
                text:
                    'Worktree 初始化命令执行失败${(worktree.setupError ?? '').trim().isNotEmpty ? '：${worktree.setupError!.trim()}' : ''}',
                children: [
                  Wrap(
                    spacing: 8 * k,
                    runSpacing: 6 * k,
                    children: [
                      TapButton(
                        label: '复制错误信息',
                        icon: TapIcon.copy,
                        iconSize: 13,
                        small: true,
                        onPressed: () {
                          final errText = (worktree.setupError ?? '').trim();
                          final prompt = 'Worktree 初始化命令执行失败，请排查原因：\n$errText';
                          final put = SessionHandles.feedback(session.id, ComposerFeedback(compose: (_) => prompt));
                          if (put != null) {
                            unawaited(put);
                            widget.onClose();
                          } else {
                            unawaited(Clipboard.setData(ClipboardData(text: prompt)));
                          }
                        },
                      ),
                    ],
                  ),
                ],
              ),
            if (status != null && !status.exists)
              const _Note(warning: true, text: 'worktree 目录已经不在了（可能在别处删掉了）。分支还在的话仍然可以合并回去；要清掉这个记录，用「删除 worktree…」。'),
            if (status == null)
              if (_error != null)
                FormError(_error!)
              else
                Semantics(
                  liveRegion: true,
                  child: Row(
                    spacing: 8 * k,
                    children: [
                      Spinner(size: 16 * k, color: c.mutedFg),
                      Text('正在读取 worktree 的状态…', style: TapText.sans(12.0714, height: 18.1071, color: c.mutedFg)),
                    ],
                  ),
                )
            else
              switch (widget.kind) {
                WorktreeKind.merge => _MergeBody(
                  api: api,
                  path: _path,
                  session: session,
                  worktree: worktree,
                  projectPath: project?.path,
                  status: status,
                  onClose: widget.onClose,
                  onOpenSync: widget.onOpenSync,
                  onDone: widget.onDone,
                  onChanged: _read,
                ),
                WorktreeKind.sync => _SyncBody(
                  api: api,
                  path: _path,
                  session: session,
                  worktree: worktree,
                  status: status,
                  onClose: widget.onClose,
                  onDone: widget.onDone,
                  onChanged: _read,
                ),
                WorktreeKind.remove => _RemoveBody(
                  api: api,
                  path: _path,
                  session: session,
                  worktree: worktree,
                  status: status,
                  onClose: widget.onClose,
                  onDone: widget.onDone,
                  onChanged: _read,
                ),
              },
          ],
        ),
      ],
    );
  }
}

/// 畫面頂端：分支、和 base 比起來怎麼樣、沒提交的改動。
class _Summary extends StatelessWidget {
  const _Summary({required this.worktree, required this.status});

  final Worktree worktree;
  final WorktreeStatus? status;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final status = this.status;
    final code = TapText.mono(12.0714, height: 18.1071, weight: FontWeight.w500, color: c.fg);
    return Container(
      padding: EdgeInsets.only(bottom: 12 * k),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: c.border, width: k),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 4 * k,
        children: [
          Wrap(
            spacing: 6 * k,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              TapIconView(TapIcon.gitBranch, size: 14 * k, color: c.mutedFg),
              Text(worktree.branch, style: code),
              ExcludeSemantics(
                child: Text('→', style: TapText.sans(12.5357, height: 18.8036, color: c.mutedFg)),
              ),
              Text(worktree.base, style: code),
            ],
          ),
          if (worktree.linked.isNotEmpty || worktree.copied.isNotEmpty)
            Text(
              [
                if (worktree.linked.isNotEmpty) '已共享 ${worktree.linked.join('、')}',
                if (worktree.copied.isNotEmpty) '已复制 ${worktree.copied.join('、')}',
              ].join(' · '),
              style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg),
            ),
          if (status != null)
            Text(
              compareText(status, worktree.base) +
                  (status.merging
                      ? (status.conflicts.isNotEmpty ? '；停在合并中，${status.conflicts.length} 个文件有冲突' : '；停在合并中，冲突已解决、还没提交')
                      : status.changes > 0
                      ? '；worktree 里有 ${status.changes} 个没提交的改动'
                      : ''),
              style: TapText.sans(11.6071, height: 17.9911, color: c.mutedFg),
            ),
        ],
      ),
    );
  }
}

/// 一塊說明（`.worktree-note`）：淡底、圓角 8；提醒的是淡橘底加三角形。[spans] 可以夾等寬字；[children] 排在字的下面
/// （有衝突的檔案、按鈕）。
class _Note extends StatelessWidget {
  const _Note({this.warning = false, this.text, this.spans, this.children = const []});

  final bool warning;
  final String? text;
  final List<(String, bool)>? spans;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final color = warning ? mix(c.warning, 0.45, c.fg) : c.fg2;
    final style = TapText.sans(11.6071, height: 18.5714, color: color);
    final words = Text.rich(
      TextSpan(
        children: [
          for (final (part, code) in spans ?? [(text ?? '', false)])
            TextSpan(
              text: part,
              style: code ? TapText.mono(10.6786, height: 18.5714, color: color) : null,
            ),
        ],
      ),
      style: style,
    );
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 11 * k, vertical: 9 * k),
      decoration: BoxDecoration(
        color: warning ? c.warningSoft : c.muted,
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8 * k,
        children: [
          if (warning)
            Padding(
              padding: EdgeInsets.only(top: 3 * k),
              child: TapIconView(TapIcon.triangleAlert, size: 15 * k, color: mix(c.warning, 0.8, c.fg)),
            ),
          Expanded(
            child: children.isEmpty
                ? words
                : Column(crossAxisAlignment: CrossAxisAlignment.start, spacing: 8 * k, children: [words, ...children]),
          ),
        ],
      ),
    );
  }
}

/// 有衝突的檔案（可折疊摘要），主操作一鍵「填入对话草稿」，合併衝突時並提供「从 base 同步…」快捷跳轉。
class _Conflicts extends StatefulWidget {
  const _Conflicts({
    required this.files,
    required this.base,
    required this.spans,
    required this.sessionId,
    required this.onClose,
    this.onOpenSync,
  });

  final List<String> files;
  final String base;
  final List<(String, bool)> spans;
  final String sessionId;
  final VoidCallback onClose;
  final VoidCallback? onOpenSync;

  @override
  State<_Conflicts> createState() => _ConflictsState();
}

class _ConflictsState extends State<_Conflicts> {
  var _copied = false;
  var _filling = false;
  var _fallbackNote = '';
  late var _filesOpen = widget.files.length <= 3;

  Future<void> _fillDraft() async {
    if (_filling) return;
    final prompt = conflictPrompt(widget.base, widget.files);
    setState(() {
      _filling = true;
      _fallbackNote = '';
    });
    try {
      final put = SessionHandles.feedback(widget.sessionId, ComposerFeedback(compose: (_) => prompt));
      if (put != null) {
        await put;
        if (mounted) widget.onClose();
        return;
      }
      await Clipboard.setData(ClipboardData(text: prompt));
      if (mounted) {
        setState(() {
          _copied = true;
          _fallbackNote = '当前会话未打开输入框，已复制到剪贴板。';
        });
      }
    } catch (_) {
      await Clipboard.setData(ClipboardData(text: prompt));
      if (mounted) {
        setState(() {
          _copied = true;
          _fallbackNote = '当前会话未打开输入框，已复制到剪贴板。';
        });
      }
    } finally {
      if (mounted) setState(() => _filling = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final files = widget.files;
    final summaryText = files.length <= 2
        ? '冲突文件（${files.length} 个）'
        : '冲突文件（${files.length} 个：${files.take(2).join('、')} 等）';
    // 外層不掛語意：按鈕的名稱會併進去，照名稱找不到。
    return SizedBox(
      child: _Note(
        warning: true,
        spans: widget.spans,
        children: [
          if (files.isNotEmpty)
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 4 * k,
              children: [
                TouchHitPad(
                  minHeight: 36,
                  child: FocusTap(
                    onTap: () => setState(() => _filesOpen = !_filesOpen),
                    radius: TapSizes.radiusXs * k,
                    unit: k,
                    child: Semantics(
                      button: true,
                      expanded: _filesOpen,
                      label: _filesOpen ? '收起冲突文件列表' : '展开冲突文件列表',
                      excludeSemantics: true,
                      onTap: () => setState(() => _filesOpen = !_filesOpen),
                      child: MouseRegion(
                        cursor: SystemMouseCursors.click,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () => setState(() => _filesOpen = !_filesOpen),
                          child: Padding(
                            padding: EdgeInsets.symmetric(vertical: 2 * k),
                            child: Row(
                              spacing: 6 * k,
                              children: [
                                AnimatedRotation(
                                  turns: _filesOpen ? 0 : -0.25,
                                  duration: TapMotion.fast,
                                  child: TapIconView(TapIcon.chevronDown, size: 13 * k, color: c.fg2),
                                ),
                                Expanded(
                                  child: Text(
                                    _filesOpen ? '冲突文件（${files.length} 个）' : summaryText,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TapText.sans(11.1429, height: 16.7143, weight: FontWeight.w500, color: c.fg),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                if (_filesOpen)
                  Padding(
                    padding: EdgeInsets.only(left: 19 * k),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (final file in files.take(20))
                          Text(file, style: TapText.mono(11.1429, height: 18.9429, color: c.fg)),
                        if (files.length > 20)
                          Text(
                            '还有 ${files.length - 20} 个文件',
                            style: TapText.sans(11.1429, height: 18.9429, color: c.fg),
                          ),
                      ],
                    ),
                  ),
              ],
            ),
          Wrap(
            spacing: 8 * k,
            runSpacing: 6 * k,
            children: [
              TouchHitPad(
                minHeight: 36,
                child: TapButton(
                  label: _filling ? '正在填入…' : '填入对话草稿',
                  small: true,
                  primary: true,
                  icon: TapIcon.messageSquareText,
                  iconSize: 14,
                  busy: _filling,
                  onPressed: _filling ? null : () => unawaited(_fillDraft()),
                ),
              ),
              if (widget.onOpenSync != null)
                TouchHitPad(
                  minHeight: 36,
                  child: TapButton(
                    label: '从 ${widget.base} 同步…',
                    small: true,
                    icon: TapIcon.refreshCw,
                    iconSize: 14,
                    onPressed: widget.onOpenSync,
                  ),
                ),
              TouchHitPad(
                minHeight: 36,
                child: TapButton(
                  label: _copied ? '已复制，贴进对话就行' : '复制给 agent 的话',
                  small: true,
                  icon: _copied ? TapIcon.check : TapIcon.copy,
                  iconSize: 14,
                  iconStroke: _copied ? 2 : 1.75,
                  onPressed: () async {
                    await Clipboard.setData(ClipboardData(text: conflictPrompt(widget.base, files)));
                    if (mounted) setState(() => _copied = true);
                  },
                ),
              ),
            ],
          ),
          if (_fallbackNote.isNotEmpty)
            Text(_fallbackNote, style: TapText.sans(11.1429, height: 16.7143, color: c.fg2)),
        ],
      ),
    );
  }
}

/// 最下面的兩顆（`.worktree-actions`）：取消與主要的動作；觸控時各佔一半，滑鼠操作時靠右。
class _Actions extends StatelessWidget {
  const _Actions({
    required this.busy,
    this.disabled = false,
    this.danger = false,
    required this.label,
    required this.icon,
    required this.onRun,
    required this.onClose,
  });

  final bool busy;
  final bool disabled;
  final bool danger;
  final String label;
  final TapIcon icon;
  final VoidCallback onRun;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final enabled = !busy && !disabled;
    final cancel = TapButton(label: '取消', onPressed: onClose);
    final run = danger
        ? _DangerAction(label: label, icon: icon, busy: busy, onPressed: enabled ? onRun : null)
        : TapButton(
            label: label,
            icon: icon,
            iconSize: 16,
            primary: true,
            spin: busy,
            onPressed: enabled ? onRun : null,
          );
    return Padding(
      padding: EdgeInsets.only(top: 2 * k),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        spacing: 8 * k,
        children: touch ? [Expanded(child: cancel), Expanded(child: run)] : [cancel, run],
      ),
    );
  }
}

/// 實心紅的主要動作（`.button.is-danger` 加 ArmedButton）：出現後 0.6 秒內按不下；按不下時是灰的。
class _DangerAction extends StatefulWidget {
  const _DangerAction({required this.label, required this.icon, required this.busy, required this.onPressed});

  final String label;
  final TapIcon icon;
  final bool busy;
  final VoidCallback? onPressed;

  @override
  State<_DangerAction> createState() => _DangerActionState();
}

class _DangerActionState extends State<_DangerAction> {
  var _armed = false;
  var _down = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer(const Duration(milliseconds: 600), () {
      if (mounted) setState(() => _armed = true);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final enabled = widget.onPressed != null;
    final live = enabled && _armed;
    final red = _down ? mix(c.destructiveFill, 0.86, c.bg) : c.destructiveFill;
    final foreground = enabled ? const Color(0xffffffff) : c.mutedFg;
    return FocusTap(
      onTap: live ? widget.onPressed : null,
      radius: TapSizes.radiusSm * k,
      unit: k,
      onPress: (down) => setState(() => _down = down),
      child: Semantics(
        button: true,
        container: true,
        enabled: live,
        label: widget.label,
        excludeSemantics: true,
        onTap: live ? widget.onPressed : null,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: live ? (_) => setState(() => _down = true) : null,
          onTapUp: (_) => setState(() => _down = false),
          onTapCancel: () => setState(() => _down = false),
          onTap: live ? widget.onPressed : null,
          child: AnimatedOpacity(
            duration: TapMotion.normal,
            opacity: enabled && !_armed ? 0.4 : 1,
            // 主題的掛勾樣式（`.button.is-danger`）。
            child: PartButton(
              variants: const {'danger-fill'},
              disabled: !live,
              active: _down,
              box: BoxDecoration(
                color: enabled ? red : c.muted,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              foreground: foreground,
              scale: k,
              builder: (context, decoration, part, ink) => Container(
                height: UiScale.touchOf(context) ? 42 : 34 * desktopPx,
                padding: EdgeInsets.symmetric(horizontal: 14 * k),
                decoration: decoration,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.center,
                  spacing: 7 * k,
                  children: [
                    if (widget.busy)
                      Spinner(size: 16 * k, color: ink)
                    else
                      TapIconView(widget.icon, size: 16 * k, color: ink),
                    Flexible(
                      child: Text(
                        PartText.text(part, TapType.buttonCase.apply(widget.label)),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: PartText.style(
                          part,
                          TapText.sans(
                            12.5357,
                            height: 18.8036,
                            weight: TapType.button,
                            letterSpacing: noSpacing,
                            color: ink,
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
      ),
    );
  }
}

/// 勾選的一列（`.check-row`）：16 見方的核取框、粗一點的一行與淡色的說明。[tall] 是刪除畫面的（`.worktree-check-row`：
/// 上下留 4，觸控時至少 44 高）；[danger] 時那一行是紅字。
class _Check extends StatelessWidget {
  const _Check({
    required this.value,
    required this.onChanged,
    required this.title,
    required this.note,
    this.tall = false,
    this.danger = false,
  });

  final bool value;
  final ValueChanged<bool> onChanged;
  final String title;
  final String note;
  final bool tall;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    return Semantics(
      checked: value,
      container: true,
      label: title,
      excludeSemantics: true,
      onTap: () => onChanged(!value),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => onChanged(!value),
        child: Container(
          constraints: tall ? BoxConstraints(minHeight: touch ? 44 : 32 * k) : null,
          padding: tall ? EdgeInsets.symmetric(vertical: 4 * k) : null,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 10 * k,
            children: [
              Padding(
                padding: EdgeInsets.only(top: 2 * k),
                child: TapCheckBox(checked: value),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TapText.sans(
                        12.5357,
                        height: 18.8036,
                        weight: FontWeight.w500,
                        color: danger ? c.destructive : c.fg,
                      ),
                    ),
                    Text(note, style: TapText.sans(11.1429, height: 17.2714, color: c.mutedFg)),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 合併方式的兩列（`.choice-list`）：說明是內文字、可以換行（`.worktree-sheet .choice-text small`）。
class _Modes extends StatelessWidget {
  const _Modes({required this.mode, required this.items, required this.onSelect});

  final MergeMode mode;
  final List<(MergeMode, String, String)> items;
  final ValueChanged<MergeMode> onSelect;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      decoration: BoxDecoration(
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(innerRadius(TapSizes.radiusMd, 1) * k),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final (index, (value, title, note)) in items.indexed)
              Semantics(
                inMutuallyExclusiveGroup: true,
                container: true,
                checked: value == mode,
                label: title,
                excludeSemantics: true,
                onTap: () => onSelect(value),
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => onSelect(value),
                  child: Container(
                    constraints: BoxConstraints(minHeight: 50 * k),
                    padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 8 * k),
                    decoration: BoxDecoration(
                      color: value == mode ? c.brandSoft : null,
                      border: index == 0
                          ? null
                          : Border(
                              top: BorderSide(color: c.border, width: k),
                            ),
                    ),
                    child: Row(
                      spacing: 12 * k,
                      children: [
                        RadioDot(on: value == mode),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                title,
                                style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w500, color: c.fg),
                              ),
                              Text(note, style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg)),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _MergeBody extends StatefulWidget {
  const _MergeBody({
    required this.api,
    required this.path,
    required this.session,
    required this.worktree,
    required this.projectPath,
    required this.status,
    required this.onClose,
    this.onOpenSync,
    required this.onDone,
    required this.onChanged,
  });

  final Api api;
  final String path;
  final Session session;
  final Worktree worktree;
  final String? projectPath;
  final WorktreeStatus status;
  final VoidCallback onClose;
  final VoidCallback? onOpenSync;
  final WorktreeDone onDone;
  final VoidCallback onChanged;

  @override
  State<_MergeBody> createState() => _MergeBodyState();
}

class _MergeBodyState extends State<_MergeBody> {
  var _mode = MergeMode.merge;

  /// 壓縮合併與「先提交」的提交信息：預填會話的標題（通常就是這段工作在做什麼）。
  late final TextEditingController _message;
  late final TextEditingController _commitMessage;

  /// worktree 裡還有沒提交的改動（派工做完了常常這樣）：預設先提交再合併，一次做完。
  var _commitFirst = true;
  var _busy = false;
  ApiError? _failure;

  @override
  void initState() {
    super.initState();
    final title = displayTitle(widget.session);
    final unnamed = title == '未命名对话';
    _message = TextEditingController(text: unnamed ? '合并 ${widget.worktree.branch}' : title);
    _commitMessage = TextEditingController(text: unnamed ? '${widget.worktree.branch} 的改动' : title);
    _message.addListener(_typed);
    _commitMessage.addListener(_typed);
  }

  @override
  void dispose() {
    _message.dispose();
    _commitMessage.dispose();
    super.dispose();
  }

  void _typed() => setState(() {});

  bool get _committing => _commitFirst && widget.status.changes > 0;

  /// 壓縮合併只寫一個提交信息：先提交的那個只留在 worktree 的分支上，跟壓縮合併的一樣就好。
  String get _commitText => _mode == MergeMode.squash ? _message.text : _commitMessage.text;

  Future<void> _merge() async {
    setState(() {
      _busy = true;
      _failure = null;
    });
    try {
      final merged = await widget.api.post<Map<String, dynamic>>(
        '${widget.path}/merge',
        mergeBody(
          _mode,
          message: _mode == MergeMode.squash ? _message.text : null,
          commit: _committing ? _commitText : null,
        ),
      );
      widget.onDone('已合并到 ${widget.worktree.base}（${merged['commit']}）', removeNext: true);
    } on ApiError catch (failure) {
      if (mounted) setState(() => _failure = failure);
      widget.onChanged();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final status = widget.status;
    final worktree = widget.worktree;
    final session = widget.session;
    final base = worktree.base;
    final committing = _committing;
    // CLI 還在這個 worktree 裡工作（不只是開著、做完了在等下一句）：提交會少了它後面的改動。
    final working = status.running && session.status == 'running' && session.cli?.state != 'idle';
    final blocker = mergeBlocker(status, worktree, committing);
    final failure = _failure;
    final conflict = failure == null ? null : worktreeFailure(failure.body);
    final commits = (status.ahead ?? 0) + (committing ? 1 : 0);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 18 * k,
      children: [
        if (status.changes > 0)
          _Check(
            value: _commitFirst,
            onChanged: (value) => setState(() => _commitFirst = value),
            title: '先提交 worktree 里 ${status.changes} 个没提交的改动',
            note: working ? '用这个 worktree 的 CLI 还在工作：等它做完了再提交，不然会少了后面的改动' : '用下面的提交信息提交，再一起合并',
          ),
        if (committing && _mode != MergeMode.squash)
          LabeledField(label: '提交信息', controller: _commitMessage, maxLength: 200),
        if (blocker != null)
          _Note(warning: true, text: blocker)
        else ...[
          _Modes(
            mode: _mode,
            onSelect: (mode) => setState(() => _mode = mode),
            items: [
              (MergeMode.merge, '合并（保留提交）', 'git merge --no-ff：在 $base 上加一个合并提交，$commits 个提交都保留'),
              (MergeMode.squash, '压缩合并', 'git merge --squash：把这些改动合成 $base 上的一个新提交'),
            ],
          ),
          if (_mode == MergeMode.squash) LabeledField(label: '提交信息', controller: _message, maxLength: 200),
          if (status.changes > 0 && !committing)
            _Note(warning: true, text: 'worktree 里还有 ${status.changes} 个没提交的改动，这些不会合并进去（勾选上面的「先提交」，或请 agent 提交）。'),
        ],
        FormNote([
          ('在主工作目录 ', false),
          (widget.projectPath ?? '项目目录', true),
          (' 执行', false),
          (status.mainChanges > 0 ? '，那里有 ${status.mainChanges} 个没提交的改动（碰到同一批文件时会拒绝）。' : '。', false),
          ('worktree 和分支都保留，合并后可以删除。', false),
        ]),
        if (failure != null && conflict?.code == 'conflict')
          _Conflicts(
            files: conflict!.files,
            base: base,
            sessionId: session.id,
            onClose: widget.onClose,
            onOpenSync: widget.onOpenSync,
            spans: [('合并有冲突，已经还原，$base 没有改动。可以先「从 $base 同步」，在 worktree 里请 agent 解决冲突后再合并：', false)],
          )
        else if (failure != null)
          FormError(failure.message),
        _Actions(
          busy: _busy,
          disabled:
              blocker != null ||
              (_mode == MergeMode.squash && _message.text.trim().isEmpty) ||
              (committing && _commitText.trim().isEmpty),
          label: committing ? '提交并合并到 $base' : '合并到 $base',
          icon: TapIcon.gitMerge,
          onRun: () => unawaited(_merge()),
          onClose: widget.onClose,
        ),
      ],
    );
  }
}

class _SyncBody extends StatefulWidget {
  const _SyncBody({
    required this.api,
    required this.path,
    required this.session,
    required this.worktree,
    required this.status,
    required this.onClose,
    required this.onDone,
    required this.onChanged,
  });

  final Api api;
  final String path;
  final Session session;
  final Worktree worktree;
  final WorktreeStatus status;
  final VoidCallback onClose;
  final WorktreeDone onDone;
  final VoidCallback onChanged;

  @override
  State<_SyncBody> createState() => _SyncBodyState();
}

class _SyncBodyState extends State<_SyncBody> {
  var _busy = false;
  ApiError? _failure;

  /// 同步回來說有衝突的檔案。
  List<String> _synced = const [];

  Future<void> _sync() async {
    setState(() {
      _busy = true;
      _failure = null;
    });
    try {
      final synced = await widget.api.post<Map<String, dynamic>>('${widget.path}/sync');
      final conflicts = [
        if (synced['conflicts'] is List)
          for (final file in synced['conflicts'] as List)
            if (file is String) file,
      ];
      widget.onChanged();
      if (conflicts.isNotEmpty) {
        if (mounted) setState(() => _synced = conflicts);
        return;
      }
      final commits = synced['commits'] is num ? (synced['commits'] as num).toInt() : 0;
      final base = widget.worktree.base;
      widget.onDone(commits > 0 ? '已从 $base 同步 $commits 个提交' : '已经是最新，$base 没有新提交');
    } on ApiError catch (failure) {
      if (mounted) setState(() => _failure = failure);
      widget.onChanged();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final status = widget.status;
    final worktree = widget.worktree;
    final session = widget.session;
    final base = worktree.base;
    final failure = _failure;
    final failed = failure == null ? null : worktreeFailure(failure.body);
    final conflicts = _synced.isNotEmpty
        ? _synced
        : failed?.code == 'conflict'
        ? failed!.files
        : status.merging
        ? status.conflicts
        : const <String>[];
    // 停下來等子代理時，子代理可能還在改 worktree 裡的檔案，也算在忙。
    final working = session.status == 'running' && (session.cli?.state == 'busy' || session.cli?.state == 'background');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 18 * k,
      children: [
        FormNote([
          ('把 $base 的新提交合并进 ', false),
          (worktree.branch, true),
          ('。在 worktree 目录 ', false),
          (worktreeDir(worktree.name), true),
          (' 执行，主工作目录不受影响。', false),
        ]),
        if (conflicts.isNotEmpty)
          _Conflicts(
            files: conflicts,
            base: base,
            sessionId: session.id,
            onClose: widget.onClose,
            spans: const [
              ('有冲突，worktree 停在合并中。可以在对话里请 agent 解决冲突并提交，或在终端里 ', false),
              ('git merge --abort', true),
              (' 放弃这次同步：', false),
            ],
          )
        else ...[
          if (working) const _Note(warning: true, text: 'CLI 正在工作：同步会改动它正在用的文件，最好等这一轮结束。'),
          if (status.changes > 0) _Note(text: 'worktree 有 ${status.changes} 个没提交的改动；碰到 $base 改过的文件时会拒绝，先提交再同步。'),
          if (failure != null) FormError(failure.message),
        ],
        if (conflicts.isNotEmpty)
          Padding(
            padding: EdgeInsets.only(top: 2 * k),
            child: UiScale.touchOf(context)
                ? TapButton(label: '知道了', block: true, onPressed: widget.onClose)
                : Align(
                    alignment: Alignment.centerLeft,
                    child: TapButton(label: '知道了', onPressed: widget.onClose),
                  ),
          )
        else
          _Actions(
            busy: _busy,
            disabled: status.behind == 0,
            label: status.behind == 0 ? '已经是最新' : '同步 ${status.behind ?? ''} 个提交',
            icon: TapIcon.refreshCw,
            onRun: () => unawaited(_sync()),
            onClose: widget.onClose,
          ),
      ],
    );
  }
}

class _RemoveBody extends StatefulWidget {
  const _RemoveBody({
    required this.api,
    required this.path,
    required this.session,
    required this.worktree,
    required this.status,
    required this.onClose,
    required this.onDone,
    required this.onChanged,
  });

  final Api api;
  final String path;
  final Session session;
  final Worktree worktree;
  final WorktreeStatus status;
  final VoidCallback onClose;
  final WorktreeDone onDone;
  final VoidCallback onChanged;

  @override
  State<_RemoveBody> createState() => _RemoveBodyState();
}

class _RemoveBodyState extends State<_RemoveBody> {
  var _force = false;
  late var _deleteBranch = widget.status.merged;
  var _forceBranch = false;
  var _busy = false;
  ApiError? _failure;
  var _ending = false;
  String? _endError;

  Future<void> _terminate() async {
    setState(() {
      _ending = true;
      _endError = null;
    });
    try {
      await widget.api.post<Object?>('/sessions/${Uri.encodeComponent(widget.session.id)}/terminate');
    } on ApiError catch (failure) {
      if (mounted) setState(() => _endError = failure.message);
    } finally {
      if (mounted) setState(() => _ending = false);
    }
  }

  Future<void> _remove() async {
    setState(() {
      _busy = true;
      _failure = null;
    });
    final worktree = widget.worktree;
    try {
      final removed = await widget.api.delete<Map<String, dynamic>>(
        '${widget.path}${removeQuery(force: _force, deleteBranch: _deleteBranch, forceBranch: _forceBranch)}',
      );
      widget.onDone(
        removed['branchDeleted'] == true
            ? '已删除 worktree ${worktree.name} 和分支 ${worktree.branch}'
            : '已删除 worktree ${worktree.name}，分支 ${worktree.branch} 保留',
      );
    } on ApiError catch (failure) {
      if (mounted) setState(() => _failure = failure);
      widget.onChanged();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final status = widget.status;
    final worktree = widget.worktree;
    final session = widget.session;
    final running = session.status == 'running' || status.running;
    final unmerged = !status.merged && (status.ahead ?? 0) > 0;
    final blocked = running || (status.changes > 0 && !_force) || (_deleteBranch && unmerged && !_forceBranch);
    final failure = _failure;
    final files = failure == null ? const <String>[] : worktreeFailure(failure.body).files;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 18 * k,
      children: [
        FormNote([('删除项目里的 ', false), (worktreeDir(worktree.name), true), ('。会话和对话记录保留，之后恢复时在项目目录里继续。', false)]),
        if (running)
          _Note(
            warning: true,
            text: 'CLI 还在运行，删除前要先结束它（也会结束这一轮的工作）。',
            children: [
              TapButton(
                label: '结束 CLI',
                small: true,
                icon: TapIcon.power,
                iconSize: 14,
                spin: _ending,
                onPressed: _ending || session.status != 'running' ? null : () => unawaited(_terminate()),
              ),
              if (_endError != null)
                Text(_endError!, style: TapText.sans(11.1429, height: 17.8286, color: c.destructive)),
            ],
          ),
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 6 * k,
          children: [
            if (status.changes > 0)
              _Check(
                tall: true,
                value: _force,
                onChanged: (value) => setState(() => _force = value),
                title: '丢弃 ${status.changes} 个没提交的改动',
                note: 'git worktree remove --force；删除后找不回来',
              ),
            _Check(
              tall: true,
              value: _deleteBranch,
              onChanged: (value) => setState(() => _deleteBranch = value),
              title: '同时删除分支 ${worktree.branch}',
              note: status.merged
                  ? '改动都已经在 ${worktree.base} 里（git branch -d）'
                  : unmerged
                  ? '还有 ${status.ahead} 个提交没合并到 ${worktree.base}'
                  : '分支上没有新的提交',
            ),
            if (_deleteBranch && unmerged)
              _Check(
                tall: true,
                danger: true,
                value: _forceBranch,
                onChanged: (value) => setState(() => _forceBranch = value),
                title: '确定删除没合并的提交',
                note: 'git branch -D；这 ${status.ahead} 个提交会丢失',
              ),
          ],
        ),
        if (failure != null) FormError('${failure.message}${files.isNotEmpty ? '（${fileList(files)}）' : ''}'),
        _Actions(
          busy: _busy,
          disabled: blocked,
          danger: true,
          label: _deleteBranch ? '删除 worktree 和分支' : '删除 worktree',
          icon: TapIcon.folderX,
          onRun: () => unawaited(_remove()),
          onClose: widget.onClose,
        ),
      ],
    );
  }
}

/// 會話欄列上的小標記（網頁端 WorktreeSheets.tsx 的 WorktreeBadge、worktree.css 的 `.nav-worktree`）：分支圖示（11、線寬 2）
/// 加 worktree 名稱（等寬字 11×縮放、行高 1），淡色；放在標題那一行，不讓列變高。最寬是那一行的 40%（[maxWidth]），放不下時
/// 省略前面（預設名稱的前段都一樣：wt-月日-，後段才分得出是哪一個）；正在看的那一列換成偏品牌色。點了跟點那一列一樣。
class WorktreeBadge extends StatelessWidget {
  const WorktreeBadge({super.key, required this.name, required this.maxWidth, this.active = false});

  final String name;

  /// 最寬（那一行的 40%）。
  final double maxWidth;

  /// 正在看的那一列（`.nav-row.is-active .nav-worktree`）。
  final bool active;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    // 固定的 CSS 像素（圖示、間距）在滑鼠操作時乘 desktopPx；字跟著介面縮放，照觸控的數字寫。
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final color = active ? mix(c.brand, 0.7, c.mutedFg) : c.mutedFg;
    return ConstrainedBox(
      constraints: BoxConstraints(maxWidth: maxWidth),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 3 * px,
        children: [
          TapIconView(TapIcon.gitBranch, size: 11 * px, stroke: 2, color: color),
          Flexible(
            child: TailText(name, style: TapText.mono(10.2143, height: 10.2143, color: color)),
          ),
        ],
      ),
    );
  }
}

/// 一行字放不下時省略前面、留著結尾（網頁端 `direction: rtl` 加 `text-overflow: ellipsis`）：從前面一個字一個字拿掉，直到
/// 「…」加上剩下的放得下；省略時撐滿給的寬、靠右（跟網頁端一樣結尾貼著右緣）。
class TailText extends StatelessWidget {
  const TailText(this.text, {super.key, required this.style});

  final String text;
  final TextStyle style;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final painter = TextPainter(
        text: TextSpan(text: text, style: style),
        textDirection: TextDirection.ltr,
        textScaler: MediaQuery.textScalerOf(context),
        maxLines: 1,
      )..layout();
      if (painter.width <= box.maxWidth) {
        painter.dispose();
        return Text(text, maxLines: 1, softWrap: false, overflow: TextOverflow.clip, style: style);
      }
      var start = 0;
      while (start < text.length - 1) {
        start++;
        painter.text = TextSpan(text: '…${text.substring(start)}', style: style);
        painter.layout();
        if (painter.width <= box.maxWidth) break;
      }
      painter.dispose();
      return SizedBox(
        width: box.maxWidth,
        child: Text(
          '…${text.substring(start)}',
          maxLines: 1,
          softWrap: false,
          overflow: TextOverflow.clip,
          textAlign: TextAlign.right,
          style: style,
        ),
      );
    },
  );
}
