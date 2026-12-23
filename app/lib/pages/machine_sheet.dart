// 「本机」：整台的 CPU 與記憶體、每個會話（CLI 連同它開的程式、會話裡另外開的終端）各佔多少、已結束的會話留下來還在跑
// 的程式，以及會話結束後自動結束的程式（見 lib/logic/machine.dart、後端 resources.rs）。開著時每 3 秒量一次。會話開的程式
// 可以結束（連同它開的子程序，先問一句）；CLI 本身與會話的終端不行，要結束就結束會話、關掉終端。從其他伺服器的會話打開時
// 是那台的（標題寫那台的名稱）。對應 web/src/MachineSheet.tsx，樣式照 machine.css；數字照網頁端手機版量的
// （app/tool/spec/pages.mjs 的 machine 情境）。
import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../api/api.dart';
import '../api/models.dart';
import '../logic/agent_kinds.dart';
import '../logic/machine.dart';
import '../logic/servers.dart' show serverIcon;
import '../logic/title.dart';
import '../logic/transcript.dart' show duration;
import '../logic/usage.dart' show timeAgo;
import '../state/workspace.dart';
import '../theme/theme.dart';
import '../ui/agent_icon.dart';
import '../ui/agent_pages.dart' show DocPressable, DocScroll;
import '../ui/context_menu.dart';
import '../ui/controls.dart';
import '../ui/form.dart' show cssPx;
import '../ui/icon.dart';
import '../ui/option_menu.dart' show DangerButton;
import '../ui/sheet.dart';
import '../ui/ui_scale.dart';
import '../ui/key_focus.dart';

/// 打開「本机」（會話欄底部、狀態列「本机」的「各会话的占用」、搜尋的「本机」）：[space] 那台的。[sessions] 是現在的
/// 會話清單（照 ID 找標題與 CLI），[onOpen] 打開某個會話（這一頁先收起）。提供 [workspace] 且存在已連接中轉伺服器時，
/// 頂部可切換查看各台伺服器的佔用。
Future<void> showMachineSheet(
  BuildContext context, {
  required ServerSpace space,
  required List<Session> Function() sessions,
  required ValueChanged<String> onOpen,
  Workspace? workspace,
}) {
  final navigator = Navigator.of(context);
  final base = ModalRoute.of(context);
  final liveTitle = ValueNotifier(space.relay == null ? '本机' : (space.remote?.name ?? '服务器'));
  return showSheet<void>(
    context,
    // 其他伺服器的：標題寫那台的名稱。
    title: liveTitle.value,
    liveTitle: liveTitle,
    builder: (context) => MachineSheet(
      space: space,
      sessions: sessions,
      workspace: workspace,
      liveTitle: liveTitle,
      onOpen: (id) {
        navigator.popUntil((route) => route == base || route.isFirst);
        onOpen(id);
      },
    ),
  ).whenComplete(liveTitle.dispose);
}

const _tabular = [FontFeature.tabularFigures()];

class MachineSheet extends StatefulWidget {
  const MachineSheet({
    super.key,
    required this.space,
    required this.sessions,
    required this.onOpen,
    this.workspace,
    this.liveTitle,
  });

  final ServerSpace space;
  final List<Session> Function() sessions;
  final ValueChanged<String> onOpen;
  final Workspace? workspace;
  final ValueNotifier<String>? liveTitle;

  @override
  State<MachineSheet> createState() => _MachineSheetState();
}

class _MachineSheetState extends State<MachineSheet> {
  late ServerSpace _space = widget.space;
  MachineDetail? _data;
  MachineDetail? _pendingData;
  String? _error;
  String? _host;
  String _notice = '';
  var _paused = false;
  var _askingCount = 0;
  var _askingAllLeftovers = false;
  var _endingAllLeftovers = false;
  String _endAllError = '';
  final _open = <String>{};
  Timer? _poll;
  Timer? _tick;
  VoidCallback? _stopDetail;
  var _reading = false;
  var _epoch = 0;

  Api get _api => _space.api;

  bool get _remote => _space.relay != null;

  String get _name => _remote ? (_space.remote?.name ?? '服务器') : '本机';

  bool get _frozen => _paused || _askingAllLeftovers || _askingCount > 0;

  List<ServerSpace> get _availableSpaces {
    final ws = widget.workspace;
    if (ws == null || ws.spaces.isEmpty) return const [];
    final root = ws.spaces.first;
    final relays = [
      for (final item in ws.relays)
        if (item.remote != null && item.remote!.state != 'disconnected') item,
    ];
    if (_space.relay != null && !relays.any((item) => identical(item, _space))) {
      relays.add(_space);
    }
    if (relays.isEmpty) return const [];
    return [root, ...relays];
  }

  @override
  void initState() {
    super.initState();
    _attachSpace(_space);
    // 「已运行 …」「…前结束」每秒算一次。
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && _data != null && !_paused) setState(() {});
    });
  }

  @override
  void dispose() {
    _detachSpace(_space);
    _tick?.cancel();
    super.dispose();
  }

  void _attachSpace(ServerSpace target) {
    _host = target.relay != null ? target.remote?.host : target.info?.host;
    if (target.machineDetail.value case final cached?) {
      _data = MachineDetail.fromJson(cached);
    } else {
      _data = null;
    }
    _pendingData = null;
    _error = null;
    _notice = '';
    _askingCount = 0;
    _askingAllLeftovers = false;
    _endingAllLeftovers = false;
    _endAllError = '';
    _open.clear();
    target.machineDetail.addListener(_onDetailPush);
    target.addListener(_onSpaceChanged);
    _stopDetail = target.watchMachineDetail();
    if (target.relay == null && (_host == null || _host!.isEmpty)) unawaited(_readHost(_epoch, target));
    if (!target.wsResources) {
      unawaited(_read());
      _poll = Timer.periodic(const Duration(seconds: 3), (_) {
        if (!_frozen) unawaited(_read());
      });
    }
  }

  void _detachSpace(ServerSpace target) {
    target.machineDetail.removeListener(_onDetailPush);
    target.removeListener(_onSpaceChanged);
    _stopDetail?.call();
    _stopDetail = null;
    _poll?.cancel();
    _poll = null;
  }

  void _pickSpace(ServerSpace next) {
    if (identical(next, _space)) return;
    _epoch += 1;
    _detachSpace(_space);
    widget.liveTitle?.value = next.relay == null ? '本机' : (next.remote?.name ?? '服务器');
    setState(() {
      _space = next;
      _attachSpace(next);
    });
  }

  void _applySnapshot(MachineDetail next) {
    if (_data != null && _frozen) {
      _pendingData = next;
      return;
    }
    setState(() {
      _data = next;
      _pendingData = null;
      _error = null;
    });
  }

  void _flushPendingIfReady() {
    if (_frozen || _pendingData == null) return;
    final next = _pendingData!;
    setState(() {
      _data = next;
      _pendingData = null;
      _error = null;
    });
  }

  void _onAskingChanged(bool asking) {
    _askingCount = math.max(0, _askingCount + (asking ? 1 : -1));
    if (!mounted) return;
    if (!_frozen && _pendingData != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _flushPendingIfReady();
      });
    }
  }

  void _togglePaused() {
    setState(() => _paused = !_paused);
    if (!_paused) {
      if (_pendingData != null) {
        _flushPendingIfReady();
      } else if (!_space.wsResources) {
        unawaited(_read());
      }
    }
  }

  void _onDetailPush() {
    final json = _space.machineDetail.value;
    if (!mounted || json == null) return;
    _poll?.cancel();
    _poll = null;
    _applySnapshot(MachineDetail.fromJson(json));
  }

  void _onSpaceChanged() {
    if (!mounted) return;
    if (_space.wsResources && _poll != null) {
      _poll?.cancel();
      _poll = null;
    }
    final host = _remote ? _space.remote?.host : _space.info?.host;
    if ((_host == null || _host!.isEmpty) && host != null && host.isNotEmpty) {
      setState(() => _host = host);
    }
  }

  /// 本機的主機名稱（/info 的 host）；讀不到就不寫那一行。
  Future<void> _readHost(int epoch, ServerSpace target) async {
    try {
      final info = await target.api.get<Map<String, dynamic>>('/info');
      final host = info['host'];
      if (mounted && epoch == _epoch && host is String && host.isNotEmpty) setState(() => _host = host);
    } on ApiError {
      // 不寫主機名稱。
    }
  }

  Future<void> _read({bool force = false}) async {
    if (_reading) return;
    final epoch = _epoch;
    final target = _space;
    _reading = true;
    try {
      final json = await target.api.get<Map<String, dynamic>>('/system/resources?detail=true');
      if (!mounted || epoch != _epoch) return;
      final next = MachineDetail.fromJson(json);
      if (force || _data == null || !_frozen) {
        setState(() {
          _data = next;
          _pendingData = null;
          _error = null;
        });
      } else {
        _pendingData = next;
      }
    } on ApiError catch (failure) {
      // 讀過的留在畫面上（網頁端的查詢也留著上一次的資料）。
      if (mounted && epoch == _epoch) setState(() => _error = failure.message);
    } finally {
      _reading = false;
    }
  }

  void _ended(String text) {
    _pendingData = null;
    setState(() => _notice = text);
    if (!_space.wsResources) unawaited(_read(force: true));
  }

  Future<void> _endAllLeftovers(List<MachineProcess> items) async {
    if (_endingAllLeftovers || items.isEmpty) return;
    setState(() {
      _endingAllLeftovers = true;
      _endAllError = '';
    });
    var done = 0;
    var failed = 0;
    var lastError = '';
    for (final item in items) {
      try {
        await _api.post<Map<String, dynamic>>('/system/processes/${item.pid}/terminate', {'start': item.start});
        done += 1;
      } on ApiError catch (failure) {
        failed += 1;
        if (failure.message.isNotEmpty) lastError = failure.message;
      }
    }
    if (!mounted) return;
    setState(() {
      _endingAllLeftovers = false;
      _askingAllLeftovers = false;
      if (failed > 0) {
        _endAllError = done > 0
            ? '已结束 $done 个残留程序，另有 $failed 个未能结束${lastError.isNotEmpty ? '：$lastError' : ''}'
            : (lastError.isNotEmpty ? lastError : '未能结束残留程序');
      }
    });
    if (done > 0) {
      _ended(failed > 0 ? '已结束 $done 个残留程序' : '已结束全部 $done 个残留程序');
    } else if (!_space.wsResources) {
      unawaited(_read(force: true));
    } else {
      _flushPendingIfReady();
    }
  }

  Session? _sessionOf(String id) => widget.sessions().where((session) => session.id == id).firstOrNull;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final data = _data;
    final host = _host;
    final spaces = _availableSpaces;
    final now = clock.now().millisecondsSinceEpoch;
    return DocScroll(
      top: 14,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 14 * k,
          children: [
            if (spaces.length > 1) _MachineServerPicker(spaces: spaces, current: _space, onPick: _pickSpace),
            if ((host != null && host.isNotEmpty) || data != null)
              Row(
                spacing: 8 * k,
                children: [
                  Expanded(
                    child: host != null && host.isNotEmpty
                        ? Text(
                            host,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TapText.mono(11.1429, height: 15, color: c.mutedFg),
                          )
                        : const SizedBox.shrink(),
                  ),
                  if (data != null)
                    TouchHitPad(
                      minWidth: 38,
                      minHeight: 38,
                      child: TapButton(
                        label: _paused ? '继续刷新' : '暂停刷新',
                        icon: _paused ? TapIcon.play : TapIcon.circleStop,
                        iconSize: 12 * k,
                        small: true,
                        onPressed: _togglePaused,
                      ),
                    ),
                ],
              ),
            if (data == null)
              if (_error != null)
                FormError(_error!.isNotEmpty ? _error! : (_remote ? '未能读取「$_name」的情况' : '未能读取本机的情况'))
              else
                Semantics(
                  liveRegion: true,
                  child: Row(
                    spacing: 8 * k,
                    children: [
                      Spinner(size: 14 * k, color: c.mutedFg),
                      Text('正在测量…', style: TapText.sans(12.0714, height: 18.1071, color: c.mutedFg)),
                    ],
                  ),
                )
            else ...[
              _Card(
                child: Padding(
                  padding: EdgeInsets.fromLTRB(14 * k, 12 * k, 14 * k, 14 * k),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 14 * k,
                    children: [
                      if (data.summary.cpu != null)
                        _Meter(
                          label: 'CPU',
                          value: data.summary.cpu!,
                          note:
                              '${data.summary.cores ?? '?'} 核${(data.summary.load ?? const []).isNotEmpty ? ' · 负载 ${loadText(data.summary.load!)}' : ''}',
                        ),
                      if (data.summary.memory != null)
                        _Meter(
                          label: '内存',
                          value: memoryShare(data.summary.memory!),
                          note: '${memoryText(data.summary.memory!.used)} / ${memoryText(data.summary.memory!.total)}',
                        ),
                    ],
                  ),
                ),
              ),
              if (_notice.isNotEmpty)
                Semantics(
                  liveRegion: true,
                  child: Text(_notice, style: TapText.sans(11.6071, height: 17.4107, color: c.success)),
                ),
              _Section(
                title: '会话占用',
                children: [
                  if (data.sessions.isNotEmpty)
                    _Card(
                      child: _Rows([
                        for (final item in data.sessions)
                          _SessionRow(
                            key: ValueKey(item.id),
                            api: _api,
                            item: item,
                            session: _sessionOf(item.id),
                            agents: _space.agents,
                            open: _open.contains(item.id),
                            onToggle: () =>
                                setState(() => _open.contains(item.id) ? _open.remove(item.id) : _open.add(item.id)),
                            onOpen: () => widget.onOpen(item.id),
                            onEnded: _ended,
                            onAskingChanged: _onAskingChanged,
                            now: now,
                          ),
                      ]),
                    )
                  else
                    const _Lead('没有正在运行的会话'),
                ],
              ),
              if (data.leftovers.isNotEmpty)
                _Section(
                  title: '已结束的会话留下的程序',
                  trailing: data.leftovers.length > 1 && !_askingAllLeftovers
                      ? TouchHitPad(
                          minWidth: 38,
                          minHeight: 38,
                          child: TapButton(
                            label: '全部结束…',
                            small: true,
                            quietDanger: true,
                            onPressed: () => setState(() {
                              _askingAllLeftovers = true;
                              _endAllError = '';
                            }),
                          ),
                        )
                      : null,
                  children: [
                    const _Lead('会话结束约 10 秒后，Tap-Code 自动结束其启动的程序。以下程序尚未结束，不再需要时可手动结束。'),
                    if (_askingAllLeftovers && data.leftovers.length > 1)
                      _Card(
                        child: Padding(
                          padding: EdgeInsets.symmetric(horizontal: 14 * k, vertical: 10 * k),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            spacing: 8 * k,
                            children: [
                              Text(
                                '结束全部 ${data.leftovers.length} 个残留程序及其启动的子程序？',
                                style: TapText.sans(11.6071, height: 17.4107, color: c.fg2),
                              ),
                              Wrap(
                                alignment: WrapAlignment.end,
                                spacing: 8 * k,
                                runSpacing: 6 * k,
                                children: [
                                  TouchHitPad(
                                    minWidth: 38,
                                    minHeight: 38,
                                    child: TapButton(
                                      label: '取消',
                                      small: true,
                                      onPressed: _endingAllLeftovers
                                          ? null
                                          : () {
                                              setState(() => _askingAllLeftovers = false);
                                              _flushPendingIfReady();
                                            },
                                    ),
                                  ),
                                  if (_endingAllLeftovers)
                                    const TapButton(label: '全部结束', small: true, busy: true, onPressed: null)
                                  else
                                    TouchHitPad(
                                      minWidth: 38,
                                      minHeight: 38,
                                      child: DangerButton(
                                        label: '全部结束',
                                        armKey: 'all-leftovers:${data.leftovers.length}',
                                        onPressed: () => unawaited(_endAllLeftovers(data.leftovers)),
                                      ),
                                    ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                    if (_endAllError.isNotEmpty) FormError(_endAllError),
                    _Card(
                      child: _Rows([
                        for (final item in data.leftovers)
                          _ProcessRow(
                            key: ValueKey('${item.pid}:${item.start}'),
                            api: _api,
                            item: item,
                            from: item.session == null ? null : _sessionOf(item.session!),
                            onEnded: _ended,
                            onAskingChanged: _onAskingChanged,
                            now: now,
                          ),
                      ]),
                    ),
                  ],
                ),
              if (data.reaped.isNotEmpty)
                _Section(
                  title: '已自动结束的程序',
                  children: [
                    const _Lead('会话结束后自动结束的开发服务器、未运行完的测试等，列出一天内的。'),
                    _Card(
                      child: _Rows([
                        for (final item in data.reaped)
                          _ReapedRow(item: item, from: _sessionOf(item.session), now: now),
                      ]),
                    ),
                  ],
                ),
              if (data.tapCode != null)
                _Lead('Tap-Code 执行内核：CPU ${percentText(data.tapCode!.cpu)} · ${memoryText(data.tapCode!.memory)}'),
            ],
          ],
        ),
      ],
    );
  }
}

/// 卡片（`.machine-meters`、`.machine-list:not(.is-flat)`）：1 的框、圓角 12、--panel-bg 底（對齊 SettingsCard），裡面超出圓角的裁掉。
class _Card extends StatelessWidget {
  const _Card({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final radius = BorderRadius.circular(TapSizes.radiusLg * k);
    return DecoratedBox(
      // 陰影照主題（`box-shadow: var(--card-shadow)`）；框線畫在最上面。
      decoration: BoxDecoration(
        color: c.panelBg,
        borderRadius: radius,
      ).shadowed(theme.shadows.cardShadow, theme.shadows.cardInset, scale: k),
      child: DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          border: Border.all(color: c.border, width: k),
          borderRadius: radius,
        ),
        child: Padding(
          padding: EdgeInsets.all(k),
          child: ClipRRect(borderRadius: BorderRadius.circular(innerRadius(TapSizes.radiusLg, 1) * k), child: child),
        ),
      ),
    );
  }
}

/// 一列一列，中間一條接縫（`.machine-list > li + li`）。
class _Rows extends StatelessWidget {
  const _Rows(this.children);

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (index, child) in children.indexed) ...[if (index > 0) Container(height: k, color: c.border), child],
      ],
    );
  }
}

/// 一段（`.machine-section`）：小標題（12.5×縮放、600、--fg-2），右側可選動作按鈕，下面的內容間隔 8。
class _Section extends StatelessWidget {
  const _Section({required this.title, this.trailing, required this.children});

  final String title;
  final Widget? trailing;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final heading = Semantics(
      header: true,
      child: Text(
        title,
        style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w600, color: c.fg2),
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8 * k,
      children: [
        if (trailing != null)
          Row(
            spacing: 8 * k,
            children: [
              Expanded(child: heading),
              trailing!,
            ],
          )
        else
          heading,
        ...children,
      ],
    );
  }
}

/// 說明、沒有會話、最後一行 Tap-Code 自己（`.machine-lead`、`.machine-empty`、`.machine-foot`）。
class _Lead extends StatelessWidget {
  const _Lead(this.text);

  final String text;

  @override
  Widget build(BuildContext context) =>
      Text(text, style: TapText.sans(11.1429, height: 16.7143, color: TapTheme.colorsOf(context).mutedFg));
}

/// 一條用量：寫著幾成，底下一條長條（用到 85% 以上換成提醒的顏色）。
class _Meter extends StatelessWidget {
  const _Meter({required this.label, required this.value, required this.note});

  final String label;
  final double value;
  final String note;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final share = value.clamp(0.0, 100.0);
    final high = share >= machineHigh;
    final alert = mix(c.warning, 0.75, c.fg);
    final text = percentText(value);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            Text(label, style: TapText.sans(12.0714, height: 18.1071, color: c.fg2)),
            SizedBox(width: 8 * k),
            Text(
              text,
              style: TapText.mono(13.9286, weight: FontWeight.w600, color: high ? alert : c.fg),
            ),
            SizedBox(width: 8 * k),
            Expanded(
              child: Text(
                note,
                maxLines: 1,
                textAlign: TextAlign.right,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg).copyWith(fontFeatures: _tabular),
              ),
            ),
          ],
        ),
        SizedBox(height: 6 * k),
        Semantics(
          label: label,
          value: '${share.round()}%',
          child: ClipRRect(
            borderRadius: BorderRadius.circular(3 * k),
            child: Container(
              height: 6 * k,
              color: c.muted,
              alignment: Alignment.centerLeft,
              child: TweenAnimationBuilder<double>(
                tween: Tween(end: share / 100),
                duration: const Duration(milliseconds: 300),
                curve: Curves.easeOut,
                builder: (context, shown, _) => FractionallySizedBox(
                  widthFactor: shown,
                  child: Container(
                    decoration: BoxDecoration(
                      color: high ? alert : c.brand,
                      borderRadius: BorderRadius.circular(3 * k),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// 右邊的用量（`.machine-usage`）：12×縮放、--fg-2、等寬數字。
class _Usage extends StatelessWidget {
  const _Usage(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      maxLines: 1,
      softWrap: false,
      style: TapText.sans(
        11.1429,
        height: 16.7143,
        color: TapTheme.colorsOf(context).fg2,
      ).copyWith(fontFeatures: _tabular),
    );
  }
}

/// 一個會話：一列（CLI 的圖示、標題、用量、箭頭），點開看它的程序與「打开这个会话」。
class _SessionRow extends StatelessWidget {
  const _SessionRow({
    super.key,
    required this.api,
    required this.item,
    required this.session,
    required this.agents,
    required this.open,
    required this.onToggle,
    required this.onOpen,
    required this.onEnded,
    required this.onAskingChanged,
    required this.now,
  });

  final Api api;
  final MachineSession item;
  final Session? session;
  final List<Map<String, dynamic>> agents;
  final bool open;
  final VoidCallback onToggle;
  final VoidCallback onOpen;
  final ValueChanged<String> onEnded;
  final ValueChanged<bool> onAskingChanged;
  final int now;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final session = this.session;
    final title = session != null ? displayTitle(session) : '会话';
    final usage = '${percentText(item.cpu)} · ${memoryText(item.memory)}';
    final hidden = item.count - item.processes.length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          button: true,
          container: true,
          expanded: open,
          label: '$title $usage',
          onTap: onToggle,
          excludeSemantics: true,
          child: DocPressable(
            onTap: onToggle,
            child: Container(
              constraints: BoxConstraints(minHeight: 44 * k),
              padding: EdgeInsets.only(left: 14 * k, right: 12 * k),
              child: Row(
                spacing: 10 * k,
                children: [
                  if (session != null) AgentIcon(session.agent, size: 15 * k),
                  Expanded(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w500, color: c.fg),
                    ),
                  ),
                  _Usage(usage),
                  AnimatedRotation(
                    turns: open ? 0 : -0.25,
                    duration: TapMotion.fast,
                    child: TapIconView(TapIcon.chevronDown, size: 14 * k, color: c.mutedFg),
                  ),
                ],
              ),
            ),
          ),
        ),
        if (open) ...[
          Container(height: k, color: c.border),
          ColoredBox(
            color: c.muted.withValues(alpha: 0.45),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _Rows([
                  for (final process in item.processes)
                    _ProcessRow(
                      key: ValueKey('${process.pid}:${process.start}'),
                      api: api,
                      item: process,
                      agent: session?.agent,
                      agents: agents,
                      onEnded: onEnded,
                      onAskingChanged: onAskingChanged,
                      now: now,
                    ),
                ]),
                Container(height: k, color: c.border),
                Padding(
                  padding: EdgeInsets.fromLTRB(14 * k, 2 * k, 8 * k, 4 * k),
                  child: Row(
                    children: [
                      if (hidden > 0)
                        Text('另有 $hidden 个未列出', style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg)),
                      const Spacer(),
                      TouchHitPad(
                        minWidth: 38,
                        minHeight: 38,
                        child: TapTextButton(label: '打开这个会话', onPressed: onOpen),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}

/// 一個程序：名稱與在聽的連接埠、右邊用量；第二行是命令列（點列展開完整命令、PID 與複製）、跑了多久與「结束…」。
class _ProcessRow extends StatefulWidget {
  const _ProcessRow({
    super.key,
    required this.api,
    required this.item,
    this.agent,
    this.agents = const [],
    this.from,
    required this.onEnded,
    required this.onAskingChanged,
    required this.now,
  });

  final Api api;
  final MachineProcess item;

  /// 會話本身那一列寫 CLI 的名字。
  final String? agent;
  final List<Map<String, dynamic>> agents;

  /// 留下來的程式：哪個會話開的（找不到時寫「已删除的会话」）。
  final Session? from;
  final ValueChanged<String> onEnded;
  final ValueChanged<bool> onAskingChanged;
  final int now;

  @override
  State<_ProcessRow> createState() => _ProcessRowState();
}

class _ProcessRowState extends State<_ProcessRow> {
  var _asking = false;
  var _busy = false;
  var _error = '';
  var _expanded = false;
  var _copied = false;
  Timer? _copiedTimer;

  @override
  void dispose() {
    if (_asking) widget.onAskingChanged(false);
    _copiedTimer?.cancel();
    super.dispose();
  }

  void _setAsking(bool next) {
    if (_asking == next) return;
    setState(() => _asking = next);
    widget.onAskingChanged(next);
  }

  void _copyCommand() {
    unawaited(Clipboard.setData(ClipboardData(text: widget.item.command)));
    _copiedTimer?.cancel();
    setState(() => _copied = true);
    _copiedTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  String get _name {
    final item = widget.item;
    if (item.root == 'cli') return '${widget.agent != null ? agentNameOf(widget.agent!, widget.agents) : 'CLI'}（会话本身）';
    if (item.root == 'terminal') return '终端（会话里开的）';
    return shortCommand(item.command);
  }

  Future<void> _end() async {
    final name = _name;
    setState(() {
      _busy = true;
      _error = '';
    });
    try {
      final result = await widget.api.post<Map<String, dynamic>>('/system/processes/${widget.item.pid}/terminate', {
        'start': widget.item.start,
      });
      final count = result['count'] is num ? (result['count'] as num).toInt() : 1;
      if (mounted) _setAsking(false);
      widget.onEnded(count > 1 ? '已结束「$name」和它开的 ${count - 1} 个程序' : '已结束「$name」');
    } on ApiError catch (failure) {
      if (mounted) setState(() => _error = failure.message.isNotEmpty ? failure.message : '未能结束');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final item = widget.item;
    final name = _name;
    final source = item.session == null ? '' : '来自「${widget.from != null ? displayTitle(widget.from!) : '已删除的会话'}」 · ';
    return _ProcessFrame(
      name: name,
      dim: item.root != null,
      ports: item.ports,
      usage: '${percentText(item.cpu)} · ${memoryText(item.memory)}',
      command: '$source${item.command}',
      age: '已运行 ${duration(math.max(0, widget.now - item.since))}',
      expanded: _expanded,
      onToggleDetail: () => setState(() => _expanded = !_expanded),
      action: item.root == null && !_asking ? _QuietButton(label: '结束…', onPressed: () => _setAsking(true)) : null,
      below: [
        if (_expanded) _CommandDetailBox(pid: item.pid, command: item.command, copied: _copied, onCopy: _copyCommand),
        if (_asking)
          Padding(
            padding: EdgeInsets.only(top: 4 * k),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 6 * k,
              children: [
                Text('结束「$name」和它开的程序？', style: TapText.sans(11.6071, height: 17.4107, color: c.fg2)),
                Wrap(
                  alignment: WrapAlignment.end,
                  spacing: 6 * k,
                  runSpacing: 6 * k,
                  children: [
                    TouchHitPad(
                      minWidth: 38,
                      minHeight: 38,
                      child: TapButton(label: '取消', small: true, onPressed: _busy ? null : () => _setAsking(false)),
                    ),
                    if (_busy)
                      const TapButton(label: '结束', small: true, busy: true, onPressed: null)
                    else
                      TouchHitPad(
                        minWidth: 38,
                        minHeight: 38,
                        child: DangerButton(
                          label: '结束',
                          armKey: '${item.pid}:${item.start}',
                          onPressed: () => unawaited(_end()),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
        if (_error.isNotEmpty) FormError(_error),
      ],
    );
  }
}

/// 自動結束的一組程式：名稱與結束前佔的記憶體；第二行是哪個會話開的、連同幾個、多久以前結束的；點擊展開完整命令並可複製。
class _ReapedRow extends StatefulWidget {
  const _ReapedRow({required this.item, required this.from, required this.now});

  final MachineReaped item;
  final Session? from;
  final int now;

  @override
  State<_ReapedRow> createState() => _ReapedRowState();
}

class _ReapedRowState extends State<_ReapedRow> {
  var _expanded = false;
  var _copied = false;
  Timer? _copiedTimer;

  @override
  void dispose() {
    _copiedTimer?.cancel();
    super.dispose();
  }

  void _copyCommand() {
    unawaited(Clipboard.setData(ClipboardData(text: widget.item.command)));
    _copiedTimer?.cancel();
    setState(() => _copied = true);
    _copiedTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) => _ProcessFrame(
    name: shortCommand(widget.item.command),
    dim: true,
    usage: memoryText(widget.item.memory),
    command: reapedNote(widget.item, widget.from != null ? displayTitle(widget.from!) : null),
    age: '${timeAgo(widget.item.at, widget.now)}结束',
    expanded: _expanded,
    onToggleDetail: () => setState(() => _expanded = !_expanded),
    below: [if (_expanded) _CommandDetailBox(command: widget.item.command, copied: _copied, onCopy: _copyCommand)],
  );
}

/// 展開後的完整命令詳情盒：顯示可選 PID、完整命令與「复制命令」按鈕。
class _CommandDetailBox extends StatelessWidget {
  const _CommandDetailBox({this.pid, required this.command, required this.copied, required this.onCopy});

  final int? pid;
  final String command;
  final bool copied;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      margin: EdgeInsets.only(top: 6 * k),
      padding: EdgeInsets.fromLTRB(10 * k, 8 * k, 10 * k, 8 * k),
      decoration: BoxDecoration(
        color: c.muted.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        border: Border.all(color: c.border, width: k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          Row(
            spacing: 8 * k,
            children: [
              if (pid != null)
                Container(
                  padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 2 * k),
                  decoration: BoxDecoration(
                    color: c.panelBg,
                    borderRadius: BorderRadius.circular(TapSizes.radiusXs * k),
                    border: Border.all(color: c.border, width: k),
                  ),
                  child: Text(
                    'PID $pid',
                    style: TapText.mono(10.6786, height: 15, weight: FontWeight.w500, color: c.fg2),
                  ),
                ),
              const Spacer(),
              TouchHitPad(
                minWidth: 38,
                minHeight: 38,
                child: TapButton(
                  label: copied ? '已复制' : '复制命令',
                  icon: copied ? TapIcon.check : TapIcon.copy,
                  iconSize: 12 * k,
                  small: true,
                  onPressed: onCopy,
                ),
              ),
            ],
          ),
          Text(command, style: TapText.mono(10.6786, height: 16, color: c.fg2)),
        ],
      ),
    );
  }
}

/// 程序那一列的排法（`.machine-process`）：上下 8、6，左 14 右 8；兩行之間 2。點列展開完整命令。
class _ProcessFrame extends StatelessWidget {
  const _ProcessFrame({
    required this.name,
    required this.dim,
    this.ports = const [],
    required this.usage,
    required this.command,
    required this.age,
    this.expanded = false,
    this.onToggleDetail,
    this.action,
    this.below = const [],
  });

  final String name;

  /// 會話本身、終端、已經結束的：名稱用次一級的字色。
  final bool dim;
  final List<int> ports;
  final String usage;
  final String command;
  final String age;
  final bool expanded;
  final VoidCallback? onToggleDetail;
  final Widget? action;
  final List<Widget> below;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final header = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 2 * k,
      children: [
        Row(
          spacing: 8 * k,
          children: [
            Expanded(
              child: Text.rich(
                TextSpan(
                  text: name,
                  children: [
                    for (final port in ports) ...[
                      WidgetSpan(child: SizedBox(width: 6 * k)),
                      TextSpan(
                        text: ':$port',
                        style: TapText.mono(10.6786, color: c.brand),
                      ),
                    ],
                  ],
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(12.0714, height: 18.1071, color: dim ? c.fg2 : c.fg),
              ),
            ),
            _Usage(usage),
          ],
        ),
        Row(
          spacing: 8 * k,
          children: [
            Expanded(
              child: Text(
                command,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TapText.mono(10.6786, height: 16, color: c.mutedFg),
              ),
            ),
            Text(age, maxLines: 1, softWrap: false, style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg)),
            ?action,
          ],
        ),
      ],
    );
    return Padding(
      padding: EdgeInsets.fromLTRB(14 * k, 8 * k, 8 * k, 6 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 2 * k,
        children: [
          if (onToggleDetail != null)
            MouseRegion(
              cursor: SystemMouseCursors.click,
              child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: onToggleDetail, child: header),
            )
          else
            header,
          ...below,
        ],
      ),
    );
  }
}

/// 頂部多機環境的伺服器選擇器（有在線中轉伺服器時顯示）。
class _MachineServerPicker extends StatelessWidget {
  const _MachineServerPicker({required this.spaces, required this.current, required this.onPick});

  final List<ServerSpace> spaces;
  final ServerSpace current;
  final ValueChanged<ServerSpace> onPick;

  String _labelOf(ServerSpace item) {
    if (item.relay != null) return item.remote?.name ?? item.server.name;
    final custom = item.info?.name;
    return custom != null && custom.isNotEmpty ? '本机（$custom）' : '本机';
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final remote = current.relay != null;
    final label = _labelOf(current);
    void open(BuildContext anchor) {
      final rect = overlayRect(anchor);
      showContextMenu(
        anchor,
        x: rect.left,
        y: rect.bottom + 4,
        items: [
          for (final item in spaces)
            MenuEntry(
              id: item.relay ?? 'local',
              label: _labelOf(item),
              icon: item.remote != null ? serverIcon(item.remote!) : TapIcon.server,
              run: () => onPick(item),
            ),
        ],
      );
    }

    return FocusTap(
      onTap: () => open(context),
      radius: TapSizes.radiusSm * k,
      unit: k,
      child: Semantics(
        container: true,
        button: true,
        label: '切换查看的服务器',
        value: label,
        excludeSemantics: true,
        onTap: () => open(context),
        child: Builder(
          builder: (anchor) => GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => open(anchor),
            child: Container(
              height: touch ? 40 : 32 * 13 / 14,
              padding: EdgeInsets.symmetric(horizontal: 9 * k),
              decoration: BoxDecoration(
                color: remote ? c.brandSoft : c.bg,
                border: Border.all(color: remote ? mix(c.brand, 0.45, const Color(0x00000000)) : c.border, width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              child: Row(
                children: [
                  TapIconView(TapIcon.server, size: 15, color: remote ? c.brand : c.mutedFg),
                  SizedBox(width: 6 * k),
                  Expanded(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(12.0714, height: 18.1071, color: c.fg),
                    ),
                  ),
                  TapIconView(TapIcon.chevronDown, size: 13, stroke: 2, color: remote ? c.brand : c.mutedFg),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 每一列的「结束…」（`.machine-process-sub .text-button`）：灰字，不標紅（一整列紅字太顯眼）；觸控時 38 高且外包 38×38 熱區，
/// 滑鼠 28，左右 6；按著（觸控也算）與滑鼠滑過時底色 --muted、字 --fg-2（不是共用文字按鈕的品牌色薄染）。
class _QuietButton extends StatefulWidget {
  const _QuietButton({required this.label, required this.onPressed});

  final String label;
  final VoidCallback onPressed;

  @override
  State<_QuietButton> createState() => _QuietButtonState();
}

class _QuietButtonState extends State<_QuietButton> {
  var _hover = false;
  var _down = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final lit = _down || (_hover && !touch);
    return TouchHitPad(
      minWidth: 38,
      minHeight: 38,
      child: FocusTap(
        onTap: widget.onPressed,
        radius: TapSizes.radiusSm * 7 / 8 * cssPx(context),
        unit: cssPx(context),
        child: Semantics(
          button: true,
          container: true,
          label: widget.label,
          onTap: widget.onPressed,
          excludeSemantics: true,
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            onEnter: (_) => setState(() => _hover = true),
            onExit: (_) => setState(() => _hover = false),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapDown: (_) => setState(() => _down = true),
              onTapCancel: () => setState(() => _down = false),
              onTapUp: (_) => setState(() => _down = false),
              onTap: widget.onPressed,
              child: Container(
                height: touch ? 38 : 28 * k,
                padding: EdgeInsets.symmetric(horizontal: 6 * k),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: lit ? c.muted : null,
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8 * k),
                ),
                child: Text(
                  widget.label,
                  style: TapText.sans(
                    11.6071,
                    height: 17.4107,
                    weight: FontWeight.w500,
                    color: lit ? c.fg2 : c.mutedFg,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
