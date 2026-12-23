// Antigravity Auto 模式不可用時的說明與協助開啟面板（電腦置中對話框、手機右滑推入頁面，均經 showSheet）。
// 主畫面文字採平實簡體中文書面語且不含技術術語；必要路徑與系統細節收在可展開的「查看技术细节」或可複製命令框中。
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart' show SelectionArea;

import '../../api/api.dart';
import '../../api/models.dart' show Session;
import '../../cli/agy.dart' show agy;
import '../../cli/agy_auto_mode.dart';
import '../../state/workspace.dart' show ServerSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/sheet.dart';
import '../../ui/ui_scale.dart';

/// 打開 Antigravity Auto 模式說明／協助開啟面板。
Future<void> showAgyAutoSheet(
  BuildContext context, {
  required ServerSpace space,
  required String sessionId,
  required AgyAutoStatus initial,
  String? page,
  String? ownerKey,
  required ValueChanged<Session> onReplaced,
  ValueChanged<AgyAutoStatus>? onStatus,
  Duration pollInterval = const Duration(milliseconds: 800),
  int pollAttempts = 15,
}) {
  final title = switch (initial.reason) {
    AgyAutoReason.account || AgyAutoReason.unknown => 'Auto 模式暂不可用',
    _ => '开启 Auto 模式',
  };
  final liveTitle = ValueNotifier<String>(title);
  return showSheet<void>(
    context,
    title: title,
    liveTitle: liveTitle,
    builder: (sheetContext) => _AgyAutoSheetBody(
      space: space,
      sessionId: sessionId,
      initial: initial,
      page: page,
      ownerKey: ownerKey,
      liveTitle: liveTitle,
      onReplaced: onReplaced,
      onStatus: onStatus,
      pollInterval: pollInterval,
      pollAttempts: pollAttempts,
    ),
  ).whenComplete(liveTitle.dispose);
}

enum _Step { prompt, command, restartReady, working, pendingReconnect, done, account, unknown }

class _AgyAutoSheetBody extends StatefulWidget {
  const _AgyAutoSheetBody({
    required this.space,
    required this.sessionId,
    required this.initial,
    required this.liveTitle,
    required this.onReplaced,
    required this.pollInterval,
    required this.pollAttempts,
    this.page,
    this.ownerKey,
    this.onStatus,
  });

  final ServerSpace space;
  final String sessionId;
  final AgyAutoStatus initial;
  final String? page;
  final String? ownerKey;
  final ValueNotifier<String> liveTitle;
  final ValueChanged<Session> onReplaced;
  final ValueChanged<AgyAutoStatus>? onStatus;
  final Duration pollInterval;
  final int pollAttempts;

  @override
  State<_AgyAutoSheetBody> createState() => _AgyAutoSheetBodyState();
}

class _AgyAutoSheetBodyState extends State<_AgyAutoSheetBody> {
  static const _relayNotice = '当前通过中转连接，无法在该执行机器上开启 Auto 模式。请直接连接该执行机器后再操作。';

  late AgyAutoStatus _status = widget.initial;
  late String _sessionId = widget.sessionId;
  late _Step _step = _stepFor(widget.initial);
  var _busy = false;
  var _workingText = '';
  var _error = '';
  var _note = '';
  var _detailsOpen = false;
  var _copied = false;
  var _cancelledReconnect = false;
  var _watchingSpace = false;
  Timer? _copyTimer;

  bool get _relayed => widget.space.relay != null;

  static _Step _stepFor(AgyAutoStatus status) {
    if (status.isAutoActive) return _Step.done;
    if (status.reason == AgyAutoReason.account) return _Step.account;
    if (status.command != null) return _Step.command;
    if (status.restartRequired && !status.canEnable) return _Step.restartReady;
    if (status.reason == AgyAutoReason.system && status.canEnable) return _Step.prompt;
    if (status.available && status.restartRequired) return _Step.restartReady;
    return _Step.unknown;
  }

  void _syncTitle() {
    widget.liveTitle.value = switch (_step) {
      _Step.account || _Step.unknown => 'Auto 模式暂不可用',
      _Step.done => 'Auto 模式已开启',
      _ => '开启 Auto 模式',
    };
  }

  void _applyStatus(AgyAutoStatus next, {_Step? step, String? note}) {
    _status = next;
    _step = step ?? _stepFor(next);
    if (note != null) _note = note;
    _syncTitle();
    if (_step != _Step.pendingReconnect || _cancelledReconnect) _stopWatchingSpace();
    if (_sessionId == widget.sessionId) {
      updateAgyAutoMemberCheck(widget.space, _sessionId, next);
      widget.onStatus?.call(next);
    } else {
      publishAgyAutoHandoff(widget.space, _sessionId, next);
    }
  }

  void _startWatchingSpace() {
    if (_watchingSpace) return;
    _watchingSpace = true;
    widget.space.addListener(_onSpaceChanged);
  }

  void _stopWatchingSpace() {
    if (!_watchingSpace) return;
    _watchingSpace = false;
    widget.space.removeListener(_onSpaceChanged);
  }

  void _onSpaceChanged() {
    if (!mounted || _step != _Step.pendingReconnect || _cancelledReconnect || _busy) return;
    final replacement = widget.space.sessions
        .where((item) => item.replaces == _sessionId && item.id != _sessionId)
        .firstOrNull;
    if (replacement == null) return;
    _stopWatchingSpace();
    _sessionId = replacement.id;
    widget.onReplaced(replacement);
    unawaited(_verifySession(replacement.id, fallback: _status));
  }

  @override
  void dispose() {
    _stopWatchingSpace();
    _copyTimer?.cancel();
    super.dispose();
  }

  Future<void> _copyCommand() async {
    final cmd = _status.command;
    if (cmd == null || cmd.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: cmd));
    if (!mounted) return;
    _copyTimer?.cancel();
    setState(() => _copied = true);
    _copyTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  Future<void> _agreeAndEnable() async {
    if (_busy) return;
    final executable = _status.executable;
    if (executable == null || executable.isEmpty) {
      setState(() => _error = '未能获取 Antigravity 程序路径，请重新检查后再试');
      return;
    }
    setState(() {
      _busy = true;
      _error = '';
      _note = '';
      _workingText = '正在添加系统安全规则…';
    });
    try {
      final enabled = await enableAgyAutoMode(
        widget.space.api,
        executable: executable,
        sessionId: _sessionId,
        page: widget.page,
        ownerKey: widget.ownerKey,
      );
      if (!mounted) return;
      if (enabled.command != null) {
        setState(() {
          _busy = false;
          _applyStatus(enabled, step: _Step.command, note: '');
        });
        return;
      }
      if (enabled.restartRequired || enabled.available) {
        _status = enabled;
        updateAgyAutoMemberCheck(widget.space, _sessionId, enabled);
        if (_sessionId == widget.sessionId) widget.onStatus?.call(enabled);
        await _restartAndVerify(executable: enabled.executable ?? executable);
        return;
      }
      setState(() {
        _busy = false;
        _applyStatus(enabled);
      });
    } catch (error) {
      if (!mounted) return;
      await _handleError(error, forRestart: false);
    }
  }

  Future<void> _recheckAfterCommand() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = '';
      _note = '';
    });
    try {
      final fresh = await fetchAgyAutoMode(widget.space.api, sessionId: _sessionId);
      if (!mounted) return;
      if (fresh.isAutoActive) {
        setState(() {
          _busy = false;
          _applyStatus(fresh, step: _Step.done);
        });
        return;
      }
      if (fresh.reason == AgyAutoReason.account) {
        setState(() {
          _busy = false;
          _applyStatus(fresh, step: _Step.account);
        });
        return;
      }
      if (fresh.available || fresh.restartRequired) {
        _status = fresh;
        updateAgyAutoMemberCheck(widget.space, _sessionId, fresh);
        if (_sessionId == widget.sessionId) widget.onStatus?.call(fresh);
        await _restartAndVerify(executable: fresh.executable ?? _status.executable);
        return;
      }
      if (fresh.reason == AgyAutoReason.system && fresh.canEnable) {
        // 保留既有可複製命令，方便使用者確認後再試。
        final keepCommand = _status.command;
        final merged = AgyAutoStatus(
          available: fresh.available,
          reason: fresh.reason,
          message: fresh.message,
          canEnable: fresh.canEnable,
          executable: fresh.executable ?? _status.executable,
          mode: fresh.mode,
          restartRequired: fresh.restartRequired,
          command: keepCommand,
        );
        setState(() {
          _busy = false;
          _applyStatus(merged, step: keepCommand != null ? _Step.command : _Step.prompt);
          _error = '尚未检测到已生效的系统安全规则，请确认命令已在执行机器成功运行后重试';
        });
        return;
      }
      setState(() {
        _busy = false;
        _applyStatus(fresh);
      });
    } catch (error) {
      if (!mounted) return;
      await _handleError(error);
    }
  }

  Future<void> _recheckOnly() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = '';
      _note = '';
    });
    try {
      final fresh = await fetchAgyAutoMode(widget.space.api, sessionId: _sessionId);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _applyStatus(fresh);
      });
    } catch (error) {
      if (!mounted) return;
      await _handleError(error);
    }
  }

  Future<void> _restartAndVerify({String? executable}) async {
    final exec = executable ?? _status.executable;
    if (exec == null || exec.isEmpty) {
      setState(() {
        _busy = false;
        _error = '未能获取 Antigravity 程序路径，请重新检查后再试';
      });
      return;
    }
    setState(() {
      _busy = true;
      _error = '';
      _note = '';
      _cancelledReconnect = false;
      _step = _Step.working;
      _workingText = '正在重新连接会话…';
      _syncTitle();
    });
    try {
      final res = await restartAgyAutoMode(
        widget.space.api,
        sessionId: _sessionId,
        executable: exec,
        page: widget.page,
        ownerKey: widget.ownerKey,
      );
      if (!mounted) return;
      if (res.pendingReconnect && res.session == null) {
        setState(() {
          _busy = false;
          _applyStatus(res, step: _Step.pendingReconnect);
        });
        _startWatchingSpace();
        // 若接替會話已先出現在工作區清單中，立刻進入複查。
        _onSpaceChanged();
        return;
      }
      final nextSession = res.session;
      if (nextSession != null) {
        _sessionId = nextSession.id;
        widget.onReplaced(nextSession);
      }
      await _verifySession(_sessionId, fallback: res);
    } catch (error) {
      if (!mounted) return;
      await _handleError(error, forRestart: true);
    }
  }

  /// 對接替後的新會話輪詢 `GET /agents/agy/auto-mode?sessionId=<新 ID>`，
  /// 確認實際審批模式並將結果發布給新會話的 `SessionOptions`。
  Future<void> _verifySession(String targetSessionId, {required AgyAutoStatus fallback}) async {
    if (!mounted) return;
    setState(() {
      _busy = true;
      _error = '';
      _note = '';
      _step = _Step.working;
      _workingText = '正在确认实际审批模式…';
      _syncTitle();
    });
    AgyAutoStatus? verified;
    Object? lastError;
    for (var attempt = 0; attempt < widget.pollAttempts; attempt++) {
      if (!mounted) return;
      try {
        final next = await fetchAgyAutoMode(widget.space.api, sessionId: targetSessionId);
        verified = next;
        lastError = null;
        if (!mounted) return;
        if (next.isAutoActive ||
            next.reason == AgyAutoReason.account ||
            (!next.available && !next.restartRequired) ||
            (next.mode != null && next.mode!.isNotEmpty)) {
          break;
        }
      } catch (error) {
        lastError = error;
      }
      if (attempt + 1 < widget.pollAttempts) {
        await Future<void>.delayed(widget.pollInterval);
      }
    }
    if (!mounted) return;
    if (verified == null && lastError != null) {
      await _handleError(lastError, forRestart: true);
      return;
    }
    final finalStatus = verified ?? fallback;
    if (finalStatus.isAutoActive) {
      setState(() {
        _busy = false;
        _applyStatus(finalStatus, step: _Step.done);
      });
      return;
    }
    if (finalStatus.reason == AgyAutoReason.account) {
      setState(() {
        _busy = false;
        _applyStatus(finalStatus, step: _Step.account);
      });
      return;
    }
    final actualLabel = finalStatus.mode != null ? agy.modeLabel(finalStatus.mode!) : null;
    final note = actualLabel != null
        ? '会话已重新连接，当前实际审批模式为「$actualLabel」，尚未进入 Auto 模式。'
        : '会话已重新连接，程序尚未回报实际审批模式。请稍后点击「重新检查」确认。';
    setState(() {
      _busy = false;
      _applyStatus(finalStatus, step: _Step.unknown, note: note);
    });
  }

  Future<void> _cancelPendingReconnect() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = '';
    });
    try {
      await cancelAgyAutoReconnect(widget.space.api, _sessionId);
      if (!mounted) return;
      _stopWatchingSpace();
      setState(() {
        _busy = false;
        _cancelledReconnect = true;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = _friendlyError(error, forRestart: true);
      });
    }
  }

  Future<void> _handleError(Object error, {bool forRestart = false}) async {
    final msg = _friendlyError(error, forRestart: forRestart);
    // 遇到 409（帳號不支援、路徑變化等）時重新讀取最新狀態以呈現正確畫面。
    if (error is ApiError && error.status == 409) {
      try {
        final fresh = await fetchAgyAutoMode(widget.space.api, sessionId: _sessionId);
        if (!mounted) return;
        setState(() {
          _busy = false;
          _applyStatus(fresh);
          if (fresh.reason != AgyAutoReason.account) _error = msg;
        });
        return;
      } catch (_) {}
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (_step == _Step.working) {
        _step = _status.command != null
            ? _Step.command
            : _status.restartRequired && !_status.canEnable
            ? _Step.restartReady
            : _Step.prompt;
        _syncTitle();
      }
      _error = msg;
    });
  }

  String _friendlyError(Object error, {bool forRestart = false}) {
    if (error is ApiError) {
      if (error.status == 403) {
        return forRestart ? '当前通过中转连接，无法在此执行机器上重新连接会话。请直接连接该执行机器后再操作。' : '当前通过中转连接，无法在此执行机器上添加系统安全规则。请直接连接该执行机器后再操作。';
      }
      if (error.code == 'input_control_required') {
        return '输入权在另一台设备上，请先切换输入权至本机后再操作。';
      }
      final raw = error.message.trim();
      if (raw.isNotEmpty && !containsAgyTechnicalJargon(raw)) return raw;
      return '操作未能完成，请展开技术细节查看原因后重试。';
    }
    return '操作未能完成，请稍后重试。';
  }

  String _plainUnknownExplanation() {
    if (_note.isNotEmpty) return _note;
    final raw = _status.message.trim();
    if (raw.isNotEmpty && !containsAgyTechnicalJargon(raw)) return raw;
    return '当前未能确认运行环境是否支持 Auto 模式，会话保持原有审批模式不变。';
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final mobile = UiScale.mobileOf(context);
    final bodyStyle = TapText.sans(
      12.5,
      height: 19.5,
      color: c.fg,
    ).copyWith(leadingDistribution: TextLeadingDistribution.even);
    final mutedStyle = TapText.sans(
      11.8,
      height: 18.0,
      color: c.mutedFg,
    ).copyWith(leadingDistribution: TextLeadingDistribution.even);

    final actualMode = _status.mode != null && (_status.mode != 'auto' || _status.available)
        ? agy.modeLabel(_status.mode!)
        : null;

    final children = <Widget>[
      switch (_step) {
        _Step.prompt => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 10 * k,
          children: [
            Text('当前系统限制了运行隔离环境，Antigravity 暂时无法使用 Auto 模式。', style: bodyStyle),
            _InfoCard(
              children: [
                Text('同意并开启后，Tap-Code 将执行以下操作：', style: bodyStyle.copyWith(fontWeight: tapWeight(FontWeight.w600))),
                SizedBox(height: 6 * k),
                Text(
                  '1. 为执行机器上的 Antigravity 添加一条系统安全规则（仅作用于当前程序路径）；如执行内核没有管理员权限，将提供一条命令，由您在执行机器上运行。',
                  style: mutedStyle,
                ),
                SizedBox(height: 4 * k),
                Text('2. 规则生效后重新连接当前会话，并以 Auto 模式继续这段对话。', style: mutedStyle),
              ],
            ),
            if (_relayed) _Banner(tone: _BannerTone.warn, text: _relayNotice),
            _buildTechDetails(context, k, mutedStyle),
          ],
        ),
        _Step.command => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 10 * k,
          children: [
            Text(
              '当前执行内核没有管理员权限，无法自动写入系统安全规则。请复制下方命令，在执行机器的 bash 或 zsh 终端中运行（不支持 fish），完成后点击「已执行，重新检查」。',
              style: bodyStyle,
            ),
            _CommandBox(command: _status.command ?? '', copied: _copied, onCopy: _copyCommand),
            Text('该规则仅授权当前程序路径；检查通过后将自动重新连接当前会话以生效。', style: mutedStyle),
            if (_relayed) _Banner(tone: _BannerTone.warn, text: _relayNotice),
          ],
        ),
        _Step.restartReady => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 10 * k,
          children: [
            Text('系统安全规则已就绪，需要重新连接当前会话以启用 Auto 模式并确认实际审批模式。', style: bodyStyle),
            if (actualMode != null) Text('当前实际审批模式：$actualMode', style: mutedStyle),
            if (_relayed) _Banner(tone: _BannerTone.warn, text: _relayNotice),
            _buildTechDetails(context, k, mutedStyle),
          ],
        ),
        _Step.working => Padding(
          padding: EdgeInsets.symmetric(vertical: 16 * k),
          child: Row(
            spacing: 10 * k,
            children: [
              Spinner(size: 16 * k, color: c.brand, stroke: 2),
              Expanded(child: Text(_workingText, style: bodyStyle)),
            ],
          ),
        ),
        _Step.pendingReconnect => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 10 * k,
          children: [
            _Banner(
              tone: _BannerTone.info,
              text: _cancelledReconnect ? '已取消排定的重新连接。当前会话维持原有审批模式。' : '当前回合尚未结束，已排定在本轮结束后重新连接会话并启用 Auto 模式。',
            ),
            if (!_cancelledReconnect) Text('重新连接完成后，程序将回报实际审批模式；如需撤回，可点击下方「取消重连」。', style: mutedStyle),
          ],
        ),
        _Step.done => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 10 * k,
          children: [_Banner(tone: _BannerTone.success, text: 'Auto 模式已开启，当前会话已按 Auto 模式运行。')],
        ),
        _Step.account => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 10 * k,
          children: [
            _Banner(tone: _BannerTone.warn, text: '当前账号尚不支持 Auto 模式，暂无法开启。'),
            Text('该限制由当前登录账号的权限范围决定，Tap-Code 无法代为开启，请更换受支持的账号后再试。', style: mutedStyle),
            if (actualMode != null) Text('当前实际审批模式：$actualMode', style: mutedStyle),
          ],
        ),
        _Step.unknown => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 10 * k,
          children: [
            _Banner(tone: _BannerTone.warn, text: _plainUnknownExplanation()),
            if (actualMode != null) Text('当前实际审批模式：$actualMode', style: mutedStyle),
            _buildTechDetails(context, k, mutedStyle),
          ],
        ),
      },
      if (_error.isNotEmpty) ...[SizedBox(height: 10 * k), _Banner(tone: _BannerTone.error, text: _error)],
      SizedBox(height: 16 * k),
      _buildActions(context, k),
    ];

    final pad = mobile ? EdgeInsets.fromLTRB(16 * k, 16 * k, 16 * k, 20 * k) : EdgeInsets.all(20 * k);
    return SingleChildScrollView(
      padding: pad,
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
    );
  }

  Widget _buildTechDetails(BuildContext context, double k, TextStyle mutedStyle) {
    final exec = _status.executable;
    final rawMessage = _status.message.trim();
    if ((exec == null || exec.isEmpty) && rawMessage.isEmpty) return const SizedBox.shrink();
    final c = TapTheme.colorsOf(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 6 * k,
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: Semantics(
            container: true,
            button: true,
            label: _detailsOpen ? '收起技术细节' : '查看技术细节',
            onTap: () => setState(() => _detailsOpen = !_detailsOpen),
            child: FocusTap(
              onTap: () => setState(() => _detailsOpen = !_detailsOpen),
              radius: 6 * k,
              child: MouseRegion(
                cursor: SystemMouseCursors.click,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => setState(() => _detailsOpen = !_detailsOpen),
                  child: Padding(
                    padding: EdgeInsets.symmetric(vertical: 4 * k, horizontal: 2 * k),
                    child: ExcludeSemantics(
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 4 * k,
                        children: [
                          Text(
                            _detailsOpen ? '收起技术细节' : '查看技术细节',
                            style: TapText.sans(11.8, height: 17, color: c.mutedFg, weight: FontWeight.w500),
                          ),
                          TapIconView(
                            _detailsOpen ? TapIcon.chevronUp : TapIcon.chevronDown,
                            size: 13 * k,
                            color: c.mutedFg,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        if (_detailsOpen)
          _InfoCard(
            children: [
              if (exec != null && exec.isNotEmpty)
                SelectionArea(
                  child: Text('程序路径：$exec', style: TapText.mono(11.5, height: 17.5, color: c.fg2)),
                ),
              if (rawMessage.isNotEmpty && !containsAgyTechnicalJargon(rawMessage)) ...[
                if (exec != null && exec.isNotEmpty) SizedBox(height: 6 * k),
                Text(rawMessage, style: mutedStyle),
              ],
              SizedBox(height: 6 * k),
              Text('说明：执行机器的系统安全设置限制了程序创建隔离环境。需要为上述程序路径添加放行规则并重新连接会话，Antigravity 才能使用 Auto 模式。', style: mutedStyle),
            ],
          ),
      ],
    );
  }

  Widget _buildActions(BuildContext context, double k) {
    void close() => Navigator.of(context).maybePop();
    final buttons = switch (_step) {
      _Step.prompt => <Widget>[
        TapButton(label: '取消', onPressed: _busy ? null : close),
        TapButton(
          label: _busy ? '正在开启…' : '同意并开启',
          primary: true,
          busy: _busy,
          onPressed: _busy || _relayed ? null : _agreeAndEnable,
        ),
      ],
      _Step.command => <Widget>[
        TapButton(label: '取消', onPressed: _busy ? null : close),
        TapButton(
          label: _busy ? '正在检查…' : '已执行，重新检查',
          primary: true,
          busy: _busy,
          onPressed: _busy || _relayed ? null : _recheckAfterCommand,
        ),
      ],
      _Step.restartReady => <Widget>[
        TapButton(label: '取消', onPressed: _busy ? null : close),
        TapButton(
          label: '重新连接并开启',
          primary: true,
          busy: _busy,
          onPressed: _busy || _relayed ? null : () => _restartAndVerify(),
        ),
      ],
      _Step.working => <Widget>[TapButton(label: '关闭', onPressed: close)],
      _Step.pendingReconnect => <Widget>[
        if (!_cancelledReconnect)
          TapButton(label: '取消重连', quietDanger: true, busy: _busy, onPressed: _busy ? null : _cancelPendingReconnect),
        TapButton(label: '关闭', primary: _cancelledReconnect, onPressed: close),
      ],
      _Step.done => <Widget>[TapButton(label: '完成', primary: true, onPressed: close)],
      _Step.account => <Widget>[TapButton(label: '关闭', primary: true, onPressed: close)],
      _Step.unknown => <Widget>[
        TapButton(label: '关闭', onPressed: _busy ? null : close),
        TapButton(label: _busy ? '正在检查…' : '重新检查', primary: true, busy: _busy, onPressed: _busy ? null : _recheckOnly),
      ],
    };
    return Wrap(alignment: WrapAlignment.end, spacing: 8 * k, runSpacing: 8 * k, children: buttons);
  }
}

class _InfoCard extends StatelessWidget {
  const _InfoCard({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.all(12 * k),
      decoration: BoxDecoration(
        color: c.muted,
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
    );
  }
}

enum _BannerTone { info, warn, success, error }

class _Banner extends StatelessWidget {
  const _Banner({required this.tone, required this.text});

  final _BannerTone tone;
  final String text;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    const clear = Color(0x00000000);
    final (accent, bg, border, icon) = switch (tone) {
      _BannerTone.info => (c.brand, c.brandSoft, mix(c.brand, 0.35, clear), TapIcon.info),
      _BannerTone.warn => (c.mutedFg, c.muted, c.border, TapIcon.info),
      _BannerTone.success => (c.success, mix(c.success, 0.10, clear), mix(c.success, 0.35, clear), TapIcon.circleCheck),
      _BannerTone.error => (
        c.destructive,
        mix(c.destructive, 0.08, clear),
        mix(c.destructive, 0.35, clear),
        TapIcon.triangleAlert,
      ),
    };
    return Semantics(
      liveRegion: tone == _BannerTone.error || tone == _BannerTone.success,
      child: Container(
        padding: EdgeInsets.all(11 * k),
        decoration: BoxDecoration(
          color: bg,
          border: Border.all(color: border, width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 8 * k,
          children: [
            Padding(
              padding: EdgeInsets.only(top: 2 * k),
              child: TapIconView(icon, size: 15 * k, color: accent),
            ),
            Expanded(
              child: Text(
                text,
                style: TapText.sans(
                  12.3,
                  height: 18.5,
                  color: tone == _BannerTone.error ? c.destructive : c.fg,
                ).copyWith(leadingDistribution: TextLeadingDistribution.even),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CommandBox extends StatelessWidget {
  const _CommandBox({required this.command, required this.copied, required this.onCopy});

  final String command;
  final bool copied;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      decoration: BoxDecoration(
        color: c.muted,
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: EdgeInsets.fromLTRB(12 * k, 6 * k, 8 * k, 6 * k),
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(color: c.border, width: k),
              ),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '终端命令（bash / zsh）',
                    style: TapText.sans(11.5, height: 16, color: c.mutedFg, weight: FontWeight.w500),
                  ),
                ),
                TapButton(
                  label: copied ? '已复制' : '复制命令',
                  icon: copied ? TapIcon.check : TapIcon.copy,
                  small: true,
                  onPressed: onCopy,
                ),
              ],
            ),
          ),
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: 200 * k),
            child: SingleChildScrollView(
              padding: EdgeInsets.all(12 * k),
              child: SelectionArea(
                child: Text(command, style: TapText.mono(11.5, height: 17.5, color: c.fg)),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
