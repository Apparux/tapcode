// 右側欄的「终端」：在會話的專案目錄開 shell 跑測試、看日誌，不用離開對話（參考 CloudCLI、Claude 桌面版、Cursor）。對應
// web/src/ShellsPanel.tsx、shells.ts 與 shells.css：上方一排膠囊切換這個會話的終端（每個會話最多 4 個），下方只掛目前那一個
// 的終端畫面（terminal_view.dart 的 TerminalStage，沿用主終端的串流）；沒有終端時是空白狀態，打開分頁不會自動建立。關閉時
// 前景還有程式在跑先問一聲；結束了的可以重新打開。
// 跟網頁端不同：電腦的側欄窄時字號照舊（網頁端小兩號）；打開時回放最近一段輸出的上限照主終端的串流。
import 'dart:convert';

import 'package:flutter/widgets.dart';

import '../../api/models.dart';
import '../../api/stream.dart';
import '../../state/control_identity.dart';
import '../../logic/keys.dart';
import '../../state/session_terminal.dart';
import '../../state/workspace.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart' show Spinner, TapButton, TapTextButton, mix;
import '../../ui/form.dart' show cssPx, hitOf;
import '../../ui/icon.dart';
import '../../ui/option_menu.dart' show DangerButton;
import '../../ui/pet.dart' show Pet;
import '../../ui/toast.dart' show showToast;
import '../../ui/ui_scale.dart';
import '../../ui/view_prefs.dart';
import 'inspector_parts.dart' show InspIconButton;
import 'key_bar.dart';
import 'handoff.dart';
import 'terminal_view.dart';
import '../../ui/key_focus.dart';

/// 每個會話最多幾個附屬終端（與後端相同）。
const shellLimit = 4;

/// 後端取的名稱是「终端 N」：依號碼排，重新打開的沿用原來的號碼與位置。
int shellOrdinal(String title) {
  final match = RegExp(r'^终端 (\d+)$').firstMatch(title);
  return match == null ? 1 << 30 : int.parse(match[1]!);
}

/// 某個會話的附屬終端，依號碼排（號碼相同的依建立先後）。
List<Session> shellsOf(Iterable<Session> list, String parent) =>
    [
      for (final shell in list)
        if (shell.parent == parent) shell,
    ]..sort((a, b) {
      final order = shellOrdinal(a.title).compareTo(shellOrdinal(b.title));
      return order != 0 ? order : a.createdAt.compareTo(b.createdAt);
    });

/// 關掉一個之後改看哪一個：右邊的，沒有就左邊的。
String? shellNeighbor(List<Session> shells, String closed) {
  final index = shells.indexWhere((shell) => shell.id == closed);
  if (index == -1) return shells.firstOrNull?.id;
  if (index + 1 < shells.length) return shells[index + 1].id;
  return index > 0 ? shells[index - 1].id : null;
}

/// 各會話上次看的是哪一個終端（換分頁、收起右側欄再回來時還在原處）。
final _chosen = <String, String>{};

class ShellsPanel extends StatefulWidget {
  const ShellsPanel({
    super.key,
    required this.space,
    required this.session,
    required this.sheet,
    this.dock = false,
    this.fontSize = 12,
    this.onFontSize,
  });

  final ServerSpace space;

  /// 主會話：終端開在它的專案目錄。
  final Session session;
  final bool sheet;

  /// 電腦上放在對話下面（`.shells.is-dock`，見 shell_dock.dart）：膠囊列右邊讓出收起鍵，終端左右留 12、底下 10。
  final bool dock;
  final int fontSize;
  final ValueChanged<int>? onFontSize;

  @override
  State<ShellsPanel> createState() => _ShellsPanelState();
}

class _ShellsPanelState extends State<ShellsPanel> {
  var _ready = false;
  var _opening = false;
  final _closing = <String>{};
  var _error = '';
  ({Session shell, String command})? _confirm;
  String? _wantFocusId;
  var _focusSeq = 0;

  String get _parent => widget.session.id;
  String get _path => '/sessions/${Uri.encodeComponent(_parent)}/shells';

  @override
  void initState() {
    super.initState();
    widget.space.addListener(_changed);
    _ready = shellsOf(widget.space.shells.values, _parent).isNotEmpty;
    // 工作區事件已經帶著全部的終端；打開分頁時再讀一次這個會話的，事件斷線時也是對的。
    widget.space.api
        .get<List<dynamic>>(_path)
        .then(
          (list) {
            for (final item in list) {
              if (item is Map) widget.space.putShell(Session.fromJson(item.cast<String, dynamic>()));
            }
            if (mounted) setState(() => _ready = true);
          },
          onError: (Object _) {
            if (mounted) setState(() => _ready = true);
          },
        );
  }

  @override
  void dispose() {
    widget.space.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  void _choose(String? id, {bool focus = false}) {
    if (id == null) {
      _chosen.remove(_parent);
      _wantFocusId = null;
    } else {
      _chosen[_parent] = id;
      if (focus) {
        _wantFocusId = id;
        _focusSeq++;
      }
    }
    setState(() {});
  }

  void _showLimitHint() {
    showToast(context, '已达终端数量上限（最多 $shellLimit 个）', note: '请先关闭不再使用的终端后再新建', close: '关闭提示');
  }

  Future<void> _open([String? reopen]) async {
    if (_opening) return;
    setState(() {
      _opening = true;
      _error = '';
      _confirm = null;
    });
    try {
      final json = await widget.space.api.post<Map<String, dynamic>>(_path, {'reopen': ?reopen});
      final shell = Session.fromJson(json);
      widget.space.putShell(shell, replaces: reopen);
      if (mounted) _choose(shell.id, focus: true);
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  Future<void> _close(Session shell, List<Session> shells, {bool force = false}) async {
    if (_closing.contains(shell.id)) return;
    setState(() {
      _closing.add(shell.id);
      _error = '';
    });
    try {
      if (!force) {
        // 殼層在等輸入就直接關；有程式在前景跑（測試、開發伺服器…）先確認。
        final foreground = await widget.space.api.get<Map<String, dynamic>>(
          '/sessions/${Uri.encodeComponent(shell.id)}/foreground',
        );
        final command = foreground['command'];
        if (command is String && command.isNotEmpty) {
          if (mounted) setState(() => _confirm = (shell: shell, command: command));
          return;
        }
      }
      final next = shellNeighbor(shells, shell.id);
      await widget.space.api.delete<Object?>('/sessions/${Uri.encodeComponent(shell.id)}');
      widget.space.removeShell(shell.id);
      if (!mounted) return;
      setState(() => _confirm = null);
      if (_chosen[_parent] == shell.id || _chosen[_parent] == null) _choose(next);
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted && _closing.remove(shell.id)) setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final shells = shellsOf(widget.space.shells.values, _parent);
    final active = shells.where((shell) => shell.id == _chosen[_parent]).firstOrNull ?? shells.firstOrNull;
    final error = _error.isEmpty
        ? null
        : Padding(
            padding: EdgeInsets.fromLTRB(12 * k, 4 * k, 12 * k, 4 * k),
            child: Semantics(
              liveRegion: true,
              child: Text(_error, style: TapText.sans(11.6071, height: 17.4, color: c.destructive)),
            ),
          );
    if (shells.isEmpty) {
      if (!_ready) return const SizedBox.expand();
      // `.shells-empty`：最寬 260、置中，上下內距 24 56（對話下面的是 12），圖示在品牌色薄染的方框裡（40 見方、內距 9、
      // 圓角 11、品牌色 22% 的框），說明 12.5、行高 1.65，按鈕是品牌色框的小按鈕；各隔 10。
      return Center(
        child: SingleChildScrollView(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: 260 * k),
            child: Padding(
              padding: widget.dock
                  ? EdgeInsets.symmetric(horizontal: 16 * k, vertical: 12 * k)
                  : EdgeInsets.fromLTRB(16 * k, 24 * k, 16 * k, 56 * k),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 40 * k,
                    height: 40 * k,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: c.brandSoft,
                      border: Border.all(color: mix(c.brand, 0.22, const Color(0x00000000)), width: k),
                      borderRadius: BorderRadius.circular(TapSizes.radiusMd * 11 / 10 * k),
                    ),
                    child: TapIconView(TapIcon.squareTerminal, size: 22 * k, color: c.brand),
                  ),
                  SizedBox(height: 10 * k),
                  Text(
                    '在项目目录里开一个终端\n跑测试、看日志，不用离开对话',
                    textAlign: TextAlign.center,
                    style: TapText.sans(11.6071, height: 19.15, color: c.mutedFg),
                  ),
                  SizedBox(height: 10 * k),
                  TapButton(
                    label: _opening ? '正在打开…' : '新建终端',
                    icon: TapIcon.plus,
                    iconSize: 14,
                    small: true,
                    outline: true,
                    onPressed: _opening ? null : _open,
                  ),
                  ?error,
                ],
              ),
            ),
          ),
        ),
      );
    }
    final full = shells.length >= shellLimit;
    // `.shells-bar`：上 8、右 8、下 6、左 8（手機那一頁左 10，對話下面的 6 48 6 12），膠囊與「新建终端」隔 4；膠囊那一排
    // （`.shells-tabs`）內距 1、膠囊之間 2，放不下時左右捲。「新建终端」緊接在膠囊後面，手機那一頁是 `--hit` 見方。
    final add = widget.sheet ? hitOf(context) / k : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: widget.dock
              ? EdgeInsets.fromLTRB(12 * k, 6 * k, 48 * k, 6 * k)
              : EdgeInsets.fromLTRB((widget.sheet ? 10 : 8) * k, 8 * k, 8 * k, 6 * k),
          child: Row(
            children: [
              Flexible(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  padding: EdgeInsets.all(1 * k),
                  child: Semantics(
                    label: '终端',
                    explicitChildNodes: true,
                    child: Row(
                      children: [
                        for (final (index, shell) in shells.indexed) ...[
                          if (index > 0) SizedBox(width: 2 * k),
                          _ShellPill(
                            shell: shell,
                            active: shell.id == active?.id,
                            closing: _closing.contains(shell.id),
                            sheet: widget.sheet,
                            onTap: () {
                              setState(() => _confirm = null);
                              _choose(shell.id, focus: true);
                            },
                            onClose: () => _close(shell, shells),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
              SizedBox(width: 4 * k),
              if (full)
                Opacity(
                  opacity: 0.45,
                  child: InspIconButton(
                    icon: TapIcon.plus,
                    label: '新建终端',
                    hint: '已达终端数量上限（最多 $shellLimit 个）',
                    small: true,
                    busy: _opening,
                    width: add,
                    height: add,
                    onTap: _opening ? null : _showLimitHint,
                  ),
                )
              else
                InspIconButton(
                  icon: TapIcon.plus,
                  label: '新建终端',
                  small: true,
                  busy: _opening,
                  width: add,
                  height: add,
                  onTap: _opening ? null : _open,
                ),
              if (full) ...[
                SizedBox(width: 4 * k),
                Text('$shellLimit/$shellLimit', style: TapText.sans(10.6786, height: 16, color: c.mutedFg)),
              ],
            ],
          ),
        ),
        if (_confirm case final confirm?) ...[
          Builder(
            builder: (context) {
              final closingConfirm = _closing.contains(confirm.shell.id);
              return Container(
                margin: EdgeInsets.fromLTRB(10 * k, 0, 10 * k, 8 * k),
                padding: EdgeInsets.all(10 * k),
                decoration: BoxDecoration(
                  color: c.warningSoft,
                  borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text.rich(
                      TextSpan(
                        children: [
                          TextSpan(
                            text: confirm.command,
                            style: TextStyle(fontWeight: tapWeight(FontWeight.w600)),
                          ),
                          TextSpan(text: ' 还在运行，关闭「${confirm.shell.title}」会结束它。'),
                        ],
                      ),
                      style: TapText.sans(11.6071, height: 18, color: c.fg2),
                    ),
                    SizedBox(height: 8 * k),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        TapButton(
                          label: '取消',
                          small: true,
                          onPressed: closingConfirm ? null : () => setState(() => _confirm = null),
                        ),
                        SizedBox(width: 8 * k),
                        if (closingConfirm)
                          const TapButton(label: '正在关闭…', small: true, onPressed: null)
                        else
                          DangerButton(
                            label: '结束并关闭',
                            armKey: confirm.shell.id,
                            onPressed: () => _close(confirm.shell, shells, force: true),
                          ),
                      ],
                    ),
                  ],
                ),
              );
            },
          ),
        ],
        ?error,
        if (active != null)
          Expanded(
            child: _ShellTerminal(
              key: ValueKey(active.id),
              space: widget.space,
              shell: active,
              agent: widget.session.agent,
              sheet: widget.sheet,
              dock: widget.dock,
              fontSize: widget.fontSize,
              onFontSize: widget.onFontSize,
              reopening: _opening,
              focusTicket: active.id == _wantFocusId ? _focusSeq : 0,
              onReopen: () => _open(active.id),
            ),
          ),
      ],
    );
  }
}

/// 一個終端的膠囊（`.shell-pill`）：名稱與關閉鍵。看著的那一個浮起來（底色、一圈 1 的框線與淡陰影，深色是淡一點的底與
/// 框），其他的沒有底、字淡一點，滑過時淡灰底；結束了的名稱淡色、前面一個空心圓。電腦高 28、圓角 8，名稱左 10、12.5，
/// 關閉鍵 22 見方；手機那一頁高 `--hit`、圓角 9，名稱左 12、13，關閉鍵 28 見方（關閉鍵右邊留 3、圓角 6、淡 0.75）。
class _ShellPill extends StatefulWidget {
  const _ShellPill({
    required this.shell,
    required this.active,
    this.closing = false,
    required this.sheet,
    required this.onTap,
    required this.onClose,
  });

  final Session shell;
  final bool active;
  final bool closing;
  final bool sheet;
  final VoidCallback onTap;
  final VoidCallback onClose;

  @override
  State<_ShellPill> createState() => _ShellPillState();
}

class _ShellPillState extends State<_ShellPill> {
  var _over = false;
  var _closeOver = false;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final shell = widget.shell;
    final active = widget.active;
    final sheet = widget.sheet;
    final ended = shell.status != 'running';
    final hover = _over && !touch && !active;
    final ink = ended ? c.mutedFg : (active ? c.fg : (hover ? c.fg2 : c.mutedFg));
    final radius = BorderRadius.circular((sheet ? TapSizes.radiusSm * 9 / 8 : TapSizes.radiusSm) * k);
    final close = (sheet ? 28 : 22) * k;
    return MouseRegion(
      onEnter: (_) => setState(() => _over = true),
      onExit: (_) => setState(() => _over = false),
      child: Container(
        height: sheet ? hitOf(context) : 28 * k,
        decoration: BoxDecoration(
          color: active
              ? (theme.dark ? c.borderStrong : c.panelBg)
              : (hover ? mix(c.fg, 0.05, const Color(0x00000000)) : null),
          borderRadius: radius,
          boxShadow: active
              ? [
                  if (!theme.dark)
                    BoxShadow(color: const Color(0x0f141413), offset: Offset(0, 1 * k), blurRadius: 2 * k),
                  BoxShadow(color: c.border, spreadRadius: 1 * k),
                ]
              : null,
        ),
        // 名稱鈕撐滿膠囊的高（`height: 100%`），關閉鍵在右邊上下置中。
        child: Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            FocusTap(
              onTap: widget.onTap,
              radius: radius.topLeft.x,
              unit: k,
              child: Semantics(
                container: true,
                button: true,
                selected: active,
                label: ended ? '${shell.title}（已结束）' : shell.title,
                onTap: widget.onTap,
                excludeSemantics: true,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: widget.onTap,
                  child: Padding(
                    padding: EdgeInsets.only(left: (sheet ? 12 : 10) * k, right: 2 * k),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (ended) ...[
                          // 結束了：名稱前面一個 6 見方的空心圓（框 1.5，顏色跟字一樣）。
                          Container(
                            width: 6 * k,
                            height: 6 * k,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              border: Border.all(color: ink, width: 1.5 * k),
                            ),
                          ),
                          SizedBox(width: 6 * k),
                        ],
                        Text(
                          shell.title,
                          style: sheet
                              ? TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w500, color: ink)
                              : TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: ink),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            Center(
              widthFactor: 1,
              child: Padding(
                padding: EdgeInsets.only(right: 3 * k),
                child: FocusTap(
                  onTap: widget.closing ? null : widget.onClose,
                  radius: TapSizes.radiusXs * 6 / 5 * k,
                  unit: k,
                  child: Semantics(
                    container: true,
                    button: true,
                    label: widget.closing ? '正在关闭${shell.title}' : '关闭${shell.title}',
                    onTap: widget.closing ? null : widget.onClose,
                    excludeSemantics: true,
                    child: MouseRegion(
                      onEnter: (_) => setState(() => _closeOver = true),
                      onExit: (_) => setState(() => _closeOver = false),
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: widget.closing ? null : widget.onClose,
                        child: Container(
                          width: close,
                          height: close,
                          decoration: BoxDecoration(
                            color: _closeOver && !touch && !widget.closing ? c.muted : null,
                            borderRadius: BorderRadius.circular(TapSizes.radiusXs * 6 / 5 * k),
                          ),
                          alignment: Alignment.center,
                          child: widget.closing
                              ? Spinner(size: 12 * k, color: c.mutedFg, stroke: 1.5)
                              : Opacity(
                                  opacity: _closeOver && !touch ? 1 : 0.75,
                                  child: TapIconView(
                                    TapIcon.x,
                                    size: 12 * k,
                                    stroke: 2,
                                    color: _closeOver && !touch ? c.fg : c.mutedFg,
                                  ),
                                ),
                        ),
                      ),
                    ),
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

/// 一個終端：沿用主終端的畫面與串流。這台裝置有輸入權時終端跟著容器大小、改 PTY 的尺寸；別的裝置正在用時照 PTY 原尺寸
/// 顯示，點一下把輸入權接過來。觸控時下面是鍵帽列。
class _ShellTerminal extends StatefulWidget {
  const _ShellTerminal({
    super.key,
    required this.space,
    required this.shell,
    required this.agent,
    required this.sheet,
    this.dock = false,
    required this.fontSize,
    required this.reopening,
    this.focusTicket = 0,
    required this.onReopen,
    this.onFontSize,
  });

  final ServerSpace space;
  final Session shell;

  /// 主會話的 CLI：鍵帽列上的像素寵物照它挑吉祥物（網頁端照根元素的 data-harness，就是正在看的那個會話）。
  final String agent;
  final bool sheet;
  final bool dock;
  final int fontSize;
  final bool reopening;

  /// 桌面端新建或切換終端時遞增：連線可輸入後自動聚焦到終端輸入。
  final int focusTicket;
  final VoidCallback onReopen;
  final ValueChanged<int>? onFontSize;

  @override
  State<_ShellTerminal> createState() => _ShellTerminalState();
}

class _ShellTerminalState extends State<_ShellTerminal> {
  final _terminal = SessionTerminal(maxLines: interactiveTerminalLines);
  final _focus = FocusNode(debugLabel: 'shell');
  late final SessionStream _stream;
  ({int cols, int rows})? _fit;
  String? _sent;
  Modifiers _modifiers = noModifiers;

  /// 像素寵物蹲在鍵帽列的右上角：跟著那裡的 CompositedTransformTarget，走路的範圍照鍵帽列量。
  final _petLink = LayerLink();
  final _keysHost = GlobalKey();
  var _handledFocusTicket = 0;

  @override
  void initState() {
    super.initState();
    _stream = SessionStream(
      address: widget.space.server.connectAddress,
      token: widget.space.server.token,
      base: widget.space.api.base,
      transport: widget.space.transport,
      session: widget.shell.id,
      identity: ControlIdentity.current.forStream(
        address: widget.space.server.connectAddress,
        base: widget.space.api.base,
        server: widget.space.server.id,
        session: widget.shell.id,
        purpose: (widget.dock ? 'shell-dock' : 'shell-pane'),
      ),
      onChanged: _changed,
      onOutput: (data, live) => _terminal.write(data, live: live),
      // 回放裡記著的改大小：照順序改終端（這裡的終端照 PTY 的大小排，見 _changed）。
      onResize: (cols, rows) => _terminal.resize(cols, rows),
      onReplay: _terminal.reset,
      onModes: _terminal.applyModes,
      onBatch: _terminal.batchWrite,
      tailLimits: () => interactiveReplayTail,
    );
    _terminal.onReply = (data) {
      if (_canInput) _stream.send(utf8.encode(data)).catchError((Object _) {});
    };
    if (widget.focusTicket > 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _tryAutofocus());
    }
  }

  @override
  void didUpdateWidget(_ShellTerminal old) {
    super.didUpdateWidget(old);
    if (widget.focusTicket != old.focusTicket && widget.focusTicket > 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _tryAutofocus());
    }
  }

  void _tryAutofocus() {
    if (!mounted || widget.focusTicket == 0 || widget.focusTicket == _handledFocusTicket) return;
    if (UiScale.touchOf(context)) {
      _handledFocusTicket = widget.focusTicket;
      return;
    }
    if (!_canInput) return;
    _handledFocusTicket = widget.focusTicket;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _canInput) _focus.requestFocus();
    });
  }

  @override
  void dispose() {
    _stream.close();
    _terminal.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _changed() {
    if (!mounted) return;
    if (_stream.size case final size?) _terminal.resize(size.cols, size.rows);
    _resize();
    _tryAutofocus();
    setState(() {});
  }

  bool get _online => _stream.link == StreamLink.online;
  String get _status => _online ? (_stream.processStatus ?? widget.shell.status) : widget.shell.status;
  int? get _exitCode => _online ? _stream.exitCode : widget.shell.exitCode;
  bool get _running => _status == 'running';
  bool get _canInput => _stream.mine && _online && _running;

  /// 有輸入權時照這裡的大小排，PTY 跟著改。
  void _resize() {
    final fit = _fit;
    if (fit == null || !_canInput) return;
    final key = '${fit.cols}x${fit.rows}';
    if (_sent == key) return;
    _sent = key;
    _stream.action({'type': 'resize', 'cols': fit.cols, 'rows': fit.rows});
  }

  void _input(String data, {bool typed = false}) {
    if (!_canInput) return;
    var text = data;
    if ((_modifiers.ctrl || _modifiers.alt) && typed && data.runes.length == 1) {
      text = applyModifiers(data, _modifiers);
      setState(() => _modifiers = noModifiers);
    }
    _stream.send(utf8.encode(text)).catchError((Object _) {});
  }

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final running = _running;
    final ended = !running;
    // `.shell-view`：左右 8、下 8（手機那一頁左右 6、下面讓開 Home 指示條至少 8，鍵盤打開時 6；對話下面的 12、10），終端
    // 與鍵帽列隔 6。終端的卡片（`.shell-card`）由 TerminalStage 畫（shell: true），不再另外包一層框。
    final keyboard = MediaQuery.viewInsetsOf(context).bottom > 0;
    final safe = MediaQuery.viewPaddingOf(context).bottom;
    // 設定的「显示终端按键」關掉時不畫鍵帽（網頁端 ShellsPanel.tsx 的 touch && keybar）。
    final keys = touch && ViewPrefs.of(context).keybar && running;
    // 鍵帽列上方蹲著像素寵物（`.keybar-perch`：右邊 22、腳踩進上緣 2，手機 32×20）。網頁端這裡的 KeyBar 沒有給狀態，牠一直是
    // 閒著的樣子：走走停停、眨眼，空下來一分鐘睡覺，點牠跳一下。設定關掉「像素小图」時不畫。牠畫在整塊的最上層（疊在終端卡片
    // 的底邊上，網頁端 z-index 3），用 CompositedTransformFollower 跟著鍵帽列的右上角；放在鍵帽列的 Stack 裡的話，伸出鍵帽列
    // 的身體點不到。
    final pet = keys && ViewPrefs.mascotsOf(context) ? Pet(link: _petLink, host: _keysHost, agent: widget.agent) : null;
    final view = Padding(
      padding: widget.dock
          ? EdgeInsets.fromLTRB(12 * k, 0, 12 * k, 10 * k)
          : widget.sheet
          ? EdgeInsets.fromLTRB(6 * k, 0, 6 * k, keyboard ? 6 * k : (safe > 8 * k ? safe : 8 * k))
          : EdgeInsets.fromLTRB(8 * k, 0, 8 * k, 8 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: Stack(
              fit: StackFit.expand,
              children: [
                TerminalStage(
                  terminal: _terminal,
                  size: _stream.size,
                  fontSize: widget.fontSize,
                  agent: 'shell',
                  mine: _canInput,
                  direct: _canInput,
                  connecting: _stream.link == StreamLink.connecting,
                  focusNode: _focus,
                  shell: true,
                  onFit: (cols, rows) {
                    _fit = (cols: cols, rows: rows);
                    _resize();
                  },
                  onReader: (_) {},
                  onInput: _input,
                  onPinch: widget.onFontSize,
                  onDirect: _focus.requestFocus,
                ),
                // 斷線了、還沒結束、也不在第一次連線（`.shell-hint`）：卡片上緣往下 8（框內）、置中的淺色小膠囊。
                if (!_online && !ended && _stream.link != StreamLink.connecting)
                  Positioned(
                    top: 9 * k,
                    left: 0,
                    right: 0,
                    child: const Center(child: _ShellHint()),
                  ),
              ],
            ),
          ),
          // 別台拿著輸入權：卡片下面一列，置中（網頁端 `.shell-view > .handoff` 不疊在終端上，只讀時照樣能捲動、複製）。
          if (_online && running && !_stream.mine && !_stream.acquiring) ...[
            SizedBox(height: 6 * k),
            Handoff(inline: true, occupied: _stream.occupied, reserved: _stream.reserved, onSwitch: _stream.takeover),
          ],
          // 在別台的「设备」裡被斷開：等你按了才重新連線（撐滿一列、字靠左的文字按鈕）。
          if (_stream.kicked) ...[
            SizedBox(height: 6 * k),
            Semantics(
              container: true,
              child: TapTextButton(label: '重新连接终端', stretch: true, onPressed: _stream.reconnect),
            ),
          ],
          if (ended) ...[
            SizedBox(height: 6 * k),
            _Ended(status: _status, exitCode: _exitCode, reopening: widget.reopening, onReopen: widget.onReopen),
          ],
          // 後端回的錯誤（`.shells-error.is-bar`）：點了收起。
          if (_stream.notice.isNotEmpty && !ended) ...[
            SizedBox(height: 6 * k),
            _NoticeBar(text: _stream.notice, onDismiss: () => setState(() => _stream.notice = '')),
          ],
          if (keys) ...[
            SizedBox(height: 6 * k),
            Stack(
              key: _keysHost,
              clipBehavior: Clip.none,
              children: [
                KeyBar(
                  disabled: !_canInput,
                  modifiers: _modifiers,
                  onModifiers: (next) => setState(() => _modifiers = next),
                  onKey: (id) {
                    if (!_canInput) return;
                    _stream
                        .send(utf8.encode(encodeKey(id, _modifiers, _terminal.applicationCursor)))
                        .catchError((Object _) {});
                    if (_modifiers.ctrl || _modifiers.alt) setState(() => _modifiers = noModifiers);
                  },
                ),
                if (pet != null)
                  Positioned(
                    top: 0,
                    right: 0,
                    child: CompositedTransformTarget(link: _petLink, child: const SizedBox.shrink()),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
    // 一律包在同一個 Stack 裡（寵物出現、拿掉時終端不重建）。
    return Stack(
      fit: StackFit.passthrough,
      children: [
        view,
        if (pet != null) Positioned(left: 0, top: 0, child: pet),
      ],
    );
  }
}

/// 終端結束了（`.shell-ended`）：卡片下面一列，淡灰底、圓角 8，左邊「已结束」（後端重啟時寫「（后端重启）」，有退出碼時寫
/// 「（退出码 N）」），右邊「重新打开」（文字按鈕，前面一個逆時針的箭頭）。至少 `--hit` 高，內距右 2、左 12，字 12.5、淡色。
class _Ended extends StatelessWidget {
  const _Ended({required this.status, required this.exitCode, required this.reopening, required this.onReopen});

  final String status;
  final int? exitCode;
  final bool reopening;
  final VoidCallback onReopen;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final code = exitCode;
    final note = status == 'interrupted' ? '（执行内核重启）' : (code != null && code != 0 ? '（退出码 $code）' : '');
    return Semantics(
      container: true,
      liveRegion: true,
      child: Container(
        constraints: BoxConstraints(minHeight: hitOf(context)),
        padding: EdgeInsets.only(left: 12 * k, right: 2 * k),
        decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
        child: Row(
          children: [
            Expanded(
              child: Text('已结束$note', style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg)),
            ),
            SizedBox(width: 8 * k),
            Semantics(
              container: true,
              child: TapTextButton(
                label: '重新打开',
                icon: TapIcon.rotateCcw,
                iconSize: 13,
                height: hitOf(context),
                onPressed: reopening ? null : onReopen,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 斷線時卡片上方的提示（`.shell-hint`）：跟隨主題面板底色、細邊框、膠囊圓角，不接點擊。
class _ShellHint extends StatelessWidget {
  const _ShellHint();

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return IgnorePointer(
      child: Semantics(
        liveRegion: true,
        child: Container(
          padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 2 * k),
          decoration: BoxDecoration(
            color: c.panelBg.withValues(alpha: 0.92),
            border: Border.all(color: c.border, width: k),
            borderRadius: BorderRadius.circular(TapSizes.radiusPill),
          ),
          child: Text('正在重新连接…', style: TapText.sans(11.1429, height: 16.7143, color: c.fg2)),
        ),
      ),
    );
  }
}

/// 後端回的錯誤（`.shells-error.is-bar`）：左右 8 的外距、內距 6 10、圓角 --radius-sm、紅色 7% 的底，紅字 12.5u、行高
/// 1.55，下面多留 6；點了收起（網頁端的 title 是「知道了」）。
class _NoticeBar extends StatelessWidget {
  const _NoticeBar({required this.text, required this.onDismiss});

  final String text;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(8 * k, 0, 8 * k, 6 * k),
      child: FocusTap(
        onTap: onDismiss,
        radius: TapSizes.radiusSm * k,
        unit: k,
        child: Semantics(
          container: true,
          button: true,
          liveRegion: true,
          hint: '知道了',
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onDismiss,
            child: Container(
              padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 6 * k),
              decoration: BoxDecoration(
                color: mix(c.destructive, 0.07, const Color(0x00000000)),
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              child: Text(text, style: TapText.sans(11.6071, height: 17.9911, color: c.destructive)),
            ),
          ),
        ),
      ),
    );
  }
}
