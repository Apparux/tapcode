// 設定的「日志」（web/src/LogsPage.tsx）：後端、頁面與 macOS 的 Tap-Code.app 記下的事件與錯誤（後端見 server/src/logs.rs）。
// 新的在前；開著這一頁、App 在前景時每 3 秒拿新的。可照來源、等級與關鍵字篩選，「复制」複製篩選出來的全部。
// 純函式在 lib/logic/logs.dart。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../logic/logs.dart';
import '../../state/workspace.dart' show ServerSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/cursor_blink.dart';
import '../../ui/flex_wrap.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/menu_focus.dart' show FocusRing;
import '../../ui/press_fill.dart';
import '../../ui/ui_scale.dart';
import 'parts.dart';
import '../../platform/text_input.dart';
import 'settings.dart';

/// 一次畫幾條（多了用搜尋、篩選縮小；複製的是全部）。
const _shown = 500;
const _pollMs = 3000;

class LogsPage extends StatefulWidget {
  const LogsPage({super.key});

  @override
  State<LogsPage> createState() => _LogsPageState();
}

class _LogsPageState extends State<LogsPage> with WidgetsBindingObserver {
  late final SettingsController _controller = SettingsScope.read(context);
  late final Api _api = _controller.scopedApi;
  late final ServerSpace? _space = _controller.spaceFor(_controller.viewed);
  var _entries = <LogEntry>[];
  var _loaded = false;
  var _failed = '';
  LogFilter _filter = (query: '', source: 'all', problems: false);
  final _query = TextEditingController();
  String? _copied;
  int? _copiedSeq;
  int? _after;
  Timer? _timer;
  Timer? _copiedTimer;
  Timer? _copiedEntryTimer;
  var _visible = true;
  var _subscribed = false;
  var _paused = false;
  var _buffered = <LogEntry>[];

  bool get _useWs => _space?.wsLogs == true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _space?.listen(_onEvent);
    _space?.onReady(_resubscribe);
    _query.addListener(
      () => setState(() => _filter = (query: _query.text, source: _filter.source, problems: _filter.problems)),
    );
    _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _space?.unlisten(_onEvent);
    _space?.offReady(_resubscribe);
    _unsubscribe();
    _timer?.cancel();
    _copiedTimer?.cancel();
    _copiedEntryTimer?.cancel();
    _query.dispose();
    super.dispose();
  }

  void _togglePause() {
    setState(() {
      _paused = !_paused;
      if (!_paused) {
        if (_buffered.isNotEmpty) {
          _entries = mergeLogs(_entries, _buffered);
          _buffered = <LogEntry>[];
        }
        if (!_useWs) {
          _timer?.cancel();
          unawaited(_load());
        } else if (_visible && _loaded && !_subscribed) {
          _subscribe();
        }
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _visible = state == AppLifecycleState.resumed;
    if (!_useWs) return;
    if (_visible) {
      if (_loaded) _subscribe();
    } else {
      _unsubscribe();
    }
  }

  void _subscribe() {
    final space = _space;
    if (!mounted || space == null || !_useWs || !_visible) return;
    _subscribed = true;
    space.send({'type': 'logs', 'on': true, 'after': _after ?? 0});
  }

  void _resubscribe() {
    if (_subscribed && _visible && _useWs) _subscribe();
  }

  void _unsubscribe() {
    if (!_subscribed) return;
    _subscribed = false;
    _space?.send(const {'type': 'logs', 'on': false});
  }

  void _onEvent(Map<String, dynamic> message) {
    if (!mounted || message['type'] != 'logs' || message['entries'] is! List) return;
    _timer?.cancel();
    _timer = null;
    final incoming = [
      for (final item in message['entries'] as List)
        if (item is Map) LogEntry.fromJson(item.cast<String, dynamic>()),
    ];
    if (incoming.isEmpty) return;
    final newest = lastSeq(incoming);
    setState(() {
      if (newest != null) _after = _after == null || newest > _after! ? newest : _after;
      if (_paused) {
        _buffered = mergeLogs(_buffered, incoming);
      } else {
        _entries = mergeLogs(_entries, incoming);
      }
      _loaded = true;
      _failed = '';
    });
  }

  Future<void> _load() async {
    try {
      final since = _after == null ? '' : '&after=$_after';
      final json = await _api.get<Map<String, dynamic>>('/logs?limit=1000$since');
      if (!mounted) return;
      final incoming = [
        for (final item in json['entries'] as List? ?? const [])
          if (item is Map) LogEntry.fromJson(item.cast<String, dynamic>()),
      ];
      final newest = lastSeq(incoming);
      setState(() {
        if (newest != null) _after = _after == null || newest > _after! ? newest : _after;
        if (incoming.isNotEmpty) {
          if (_paused && _loaded) {
            _buffered = mergeLogs(_buffered, incoming);
          } else {
            _entries = mergeLogs(_entries, incoming);
          }
        }
        _loaded = true;
        _failed = '';
      });
    } catch (error) {
      if (mounted) setState(() => _failed = '$error');
    }
    if (!mounted) return;
    if (_useWs) {
      if (_visible) _subscribe();
    } else if (!_paused) {
      _timer = Timer(const Duration(milliseconds: _pollMs), _tick);
    }
  }

  /// App 在背景或已暫停時不拿，回到前景或恢復後再拿（僅舊後端降級輪詢模式使用）。
  void _tick() {
    if (_useWs || _paused) return;
    if (_visible) {
      _load();
    } else {
      _timer = Timer(const Duration(milliseconds: _pollMs), _tick);
    }
  }

  Future<void> _copy(List<LogEntry> shown) async {
    try {
      await Clipboard.setData(ClipboardData(text: logText(shown)));
      setState(() => _copied = '已复制 ${shown.length} 条');
    } catch (_) {
      setState(() => _copied = '复制失败');
    }
    _copiedTimer?.cancel();
    _copiedTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = null);
    });
  }

  Future<void> _copySingle(LogEntry entry) async {
    try {
      await Clipboard.setData(ClipboardData(text: logText([entry])));
      if (!mounted) return;
      setState(() => _copiedSeq = entry.seq);
      _copiedEntryTimer?.cancel();
      _copiedEntryTimer = Timer(const Duration(milliseconds: 1500), () {
        if (mounted) setState(() => _copiedSeq = null);
      });
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final shown = filterLogs(_entries, _filter);
    final visible = shown.length > _shown ? shown.sublist(0, _shown) : shown;
    final hasApp = _entries.any((entry) => entry.source == 'app');
    final sourceOptions = <(String, String)>[
      ('all', '全部'),
      ('server', '执行内核'),
      ('page', '客户端'),
      if (hasApp || _filter.source == 'app') ('app', '旧版托管应用'),
    ];
    // 照 clock 取現在（測試裡固定時刻，截圖才固定）。
    final now = clock.now().millisecondsSinceEpoch;
    final small = TapText.sans(11.6071, height: 17.4107, color: c.mutedFg);
    final countText = !_loaded
        ? ''
        : shown.length == _entries.length
        ? '共 ${shown.length} 条'
        : '匹配 ${shown.length} / ${_entries.length} 条';
    final pauseLabel = _paused ? (_buffered.isEmpty ? '继续' : '继续 (+${_buffered.length})') : '暂停';
    return SettingsSection(
      title: '日志',
      card: false,
      note: '记录执行内核、客户端与旧版托管应用的事件与错误，新的在前，点击单条日志可复制。执行内核的日志保存在数据目录的 logs/tap-code.log。',
      children: [
        LayoutBuilder(
          builder: (context, box) {
            final compact = sourceOptions.length > 3 && box.maxWidth < 420 * k;
            final sourceControl = compact
                ? _SourceChips(
                    value: _filter.source,
                    options: sourceOptions,
                    onChanged: (source) =>
                        setState(() => _filter = (query: _filter.query, source: source, problems: _filter.problems)),
                  )
                : TouchHitPad(
                    minHeight: 38,
                    child: SettingsSeg<String>(
                      label: '来源',
                      value: _filter.source,
                      options: sourceOptions,
                      compact: true,
                      onChanged: (source) =>
                          setState(() => _filter = (query: _filter.query, source: source, problems: _filter.problems)),
                    ),
                  );
            final problemsCheck = TouchHitPad(
              minHeight: 38,
              child: FocusTap.builder(
                onTap: () => setState(
                  () => _filter = (query: _filter.query, source: _filter.source, problems: !_filter.problems),
                ),
                builder: (context, focused) => Semantics(
                  container: true,
                  checked: _filter.problems,
                  label: '只看警告与错误',
                  excludeSemantics: true,
                  onTap: () => setState(
                    () => _filter = (query: _filter.query, source: _filter.source, problems: !_filter.problems),
                  ),
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => setState(
                      () => _filter = (query: _filter.query, source: _filter.source, problems: !_filter.problems),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 6 * k,
                      children: [
                        // 網頁端是瀏覽器原生的核取框：13 見方，外距 3 3 3 4（CSS 像素）；觸控熱區由外層 TouchHitPad 透明外擴。
                        Padding(
                          padding: EdgeInsets.fromLTRB(4 * k, 3 * k, 3 * k, 3 * k),
                          child: FocusRing(
                            on: focused,
                            unit: k,
                            child: TapCheckBox(checked: _filter.problems, size: 13),
                          ),
                        ),
                        Text('只看警告与错误', style: TapText.sans(11.6071, height: 17.4107, color: c.fg2)),
                      ],
                    ),
                  ),
                ),
              ),
            );
            final copyButton = TapButton(
              label: _copied ?? '复制',
              icon: TapIcon.copy,
              iconSize: 14,
              gap: 5,
              small: true,
              onPressed: shown.isEmpty ? null : () => _copy(shown),
            );
            final pauseButton = TapButton(
              label: pauseLabel,
              icon: _paused ? TapIcon.play : TapIcon.circleStop,
              iconSize: 13.5,
              gap: 5,
              small: true,
              onPressed: _togglePause,
            );
            return Padding(
              padding: EdgeInsets.only(bottom: 10 * k),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 8 * k,
                children: [
                  if (compact) ...[
                    _LogSearch(controller: _query),
                    sourceControl,
                    Wrap(
                      spacing: 10 * k,
                      runSpacing: 6 * k,
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [problemsCheck, copyButton],
                    ),
                  ] else
                    FlexWrap(
                      spacing: 10 * k,
                      runSpacing: 8 * k,
                      children: [
                        FlexItem(
                          // 完整的元件名稱較寬；搜尋仍可收窄，避免來源篩選提早換行。
                          basis: 120 * k,
                          grow: 1,
                          child: _LogSearch(controller: _query),
                        ),
                        sourceControl,
                        problemsCheck,
                        FlexItem(pushRight: true, child: copyButton),
                      ],
                    ),
                  if (countText.isNotEmpty || _paused)
                    Row(
                      spacing: 8 * k,
                      children: [
                        Expanded(
                          child: Wrap(
                            spacing: 8 * k,
                            runSpacing: 2 * k,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              if (countText.isNotEmpty)
                                Text(countText, style: TapText.sans(11.1429, height: 16.0, color: c.mutedFg)),
                              if (_paused)
                                Text(
                                  _buffered.isEmpty ? '已暂停实时更新' : '已暂停（有 ${_buffered.length} 条新日志待显示）',
                                  style: TapText.sans(11.1429, height: 16.0, color: c.warning),
                                ),
                            ],
                          ),
                        ),
                        pauseButton,
                      ],
                    ),
                ],
              ),
            );
          },
        ),
        if (_failed.isNotEmpty)
          Padding(
            padding: EdgeInsets.fromLTRB(2 * k, 0, 2 * k, 10 * k),
            child: Text('读取失败：$_failed', style: TapText.sans(11.6071, height: 17.4107, color: c.destructive)),
          ),
        if (!_loaded && _failed.isEmpty)
          Padding(
            padding: EdgeInsets.symmetric(vertical: 10 * k, horizontal: 2 * k),
            child: Text('正在读取…', style: small),
          )
        else if (shown.isEmpty && _loaded)
          Padding(
            padding: EdgeInsets.symmetric(vertical: 10 * k, horizontal: 2 * k),
            child: Text(_entries.isNotEmpty ? '没有符合条件的日志' : '尚无日志', style: small),
          )
        else if (visible.isNotEmpty)
          Semantics(
            label: '日志',
            container: true,
            explicitChildNodes: true,
            child: CardFrame(
              clip: true,
              child: _LogListView(entries: visible, now: now, copiedSeq: _copiedSeq, onCopyEntry: _copySingle),
            ),
          ),
        if (shown.length > _shown)
          Padding(
            padding: EdgeInsets.symmetric(vertical: 10 * k, horizontal: 2 * k),
            child: Text('只显示最新的 $_shown 条，可用搜索或筛选缩小范围；「复制」包含全部 ${shown.length} 条。', style: small),
          ),
      ],
    );
  }
}

/// 窄螢幕（<420px）的緊湊可折行來源篩選芯片，按各自文案寬度排布，避免 4 項等寬在 390px 溢出。
class _SourceChips extends StatelessWidget {
  const _SourceChips({required this.value, required this.options, required this.onChanged});

  final String value;
  final List<(String, String)> options;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final minH = UiScale.touchOf(context) ? 34.0 : 28 * k;
    return Wrap(
      spacing: 6 * k,
      runSpacing: 6 * k,
      children: [
        for (final (option, text) in options)
          Builder(
            builder: (context) {
              final selected = option == value;
              return FocusTap(
                onTap: () => onChanged(option),
                radius: TapSizes.radiusPill,
                unit: k,
                child: Semantics(
                  container: true,
                  button: true,
                  checked: selected,
                  inMutuallyExclusiveGroup: true,
                  label: text,
                  excludeSemantics: true,
                  onTap: () => onChanged(option),
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => onChanged(option),
                    child: Container(
                      constraints: BoxConstraints(minHeight: minH),
                      padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 5 * k),
                      decoration: BoxDecoration(
                        color: selected ? c.brandSoft : c.muted,
                        border: Border.all(color: selected ? c.brand.withValues(alpha: 0.45) : c.border, width: k),
                        borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Text(
                            text,
                            maxLines: 1,
                            softWrap: false,
                            style: TapText.sans(
                              11.6071,
                              height: 16.5,
                              weight: selected ? FontWeight.w500 : FontWeight.w400,
                              color: selected ? c.brand : c.fg2,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
      ],
    );
  }
}

/// 惰性渲染最多 500 條日誌：超過 6 條時於限高捲動窗內以 `ListView.builder` 按需繪製；點擊單條複製該條內容。
class _LogListView extends StatelessWidget {
  const _LogListView({required this.entries, required this.now, required this.copiedSeq, required this.onCopyEntry});

  final List<LogEntry> entries;
  final int now;
  final int? copiedSeq;
  final ValueChanged<LogEntry> onCopyEntry;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    Widget row(BuildContext context, int index) {
      final entry = entries[index];
      final copied = copiedSeq == entry.seq;
      return PressFill(
        onTap: () => onCopyEntry(entry),
        child: Semantics(
          container: true,
          button: true,
          hint: '点击复制此条日志',
          child: Container(
            padding: EdgeInsets.symmetric(vertical: 8 * k, horizontal: 12 * k),
            decoration: index == 0
                ? null
                : BoxDecoration(
                    border: Border(
                      top: BorderSide(color: c.border, width: k),
                    ),
                  ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Wrap(
                        crossAxisAlignment: WrapCrossAlignment.end,
                        spacing: 8 * k,
                        runSpacing: 2 * k,
                        children: [
                          Text(
                            logTime(entry.at, now),
                            style: TapText.mono(
                              10.6786,
                              color: c.mutedFg,
                            ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                          ),
                          Text(
                            levelNames[entry.level] ?? entry.level,
                            style: TapText.sans(
                              10.6786,
                              height: 16.0179,
                              weight: FontWeight.w600,
                              color: switch (entry.level) {
                                'warn' => c.warning,
                                'error' => c.destructive,
                                _ => c.mutedFg,
                              },
                            ),
                          ),
                          Text(logSource(entry), style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg)),
                        ],
                      ),
                    ),
                    if (copied)
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 3 * k,
                        children: [
                          TapIconView(TapIcon.check, size: 11.5 * k, stroke: 2, color: c.success),
                          Text('已复制', style: TapText.sans(10.2143, height: 15.0, color: c.success)),
                        ],
                      ),
                  ],
                ),
                Padding(
                  padding: EdgeInsets.only(top: 2 * k),
                  child: Text(entry.message, style: TapText.mono(11.1429, height: 17.2714, color: c.fg)),
                ),
              ],
            ),
          ),
        ),
      );
    }

    if (entries.length <= 6) {
      return ListView.builder(
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        padding: EdgeInsets.zero,
        itemCount: entries.length,
        itemBuilder: row,
      );
    }
    final maxH = (MediaQuery.sizeOf(context).height * 0.56).clamp(280.0, 520.0);
    return SizedBox(
      height: maxH,
      child: ListView.builder(padding: EdgeInsets.zero, itemCount: entries.length, itemBuilder: row),
    );
  }
}

/// 搜尋框（`.logs-search`）：32×縮放高，帶清除 `×` 按鈕；寬度由外層決定。
class _LogSearch extends StatefulWidget {
  const _LogSearch({required this.controller});

  final TextEditingController controller;

  @override
  State<_LogSearch> createState() => _LogSearchState();
}

class _LogSearchState extends State<_LogSearch> {
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    _focus.addListener(_changed);
    widget.controller.addListener(_changed);
  }

  @override
  void dispose() {
    _focus.removeListener(_changed);
    widget.controller.removeListener(_changed);
    _focus.dispose();
    super.dispose();
  }

  void _changed() => setState(() {});

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final focused = _focus.hasFocus;
    final hasText = widget.controller.text.isNotEmpty;
    final textStyle = TapText.sans(12.0714, height: 18.1071, color: c.fg);
    final placeholderStyle = TapText.sans(12.0714, height: 18.1071, color: c.mutedFg);
    // 不在外層重複包 Semantics，將外框樣式與水平內距交給 SizedBox 內的 CupertinoTextField，維持完整外框無障礙尺寸且僅有單一文字欄位語意節點。
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: _focus.requestFocus,
      child: SizedBox(
        width: double.infinity,
        height: 32 * 13 / 14,
        child: Stack(
          alignment: Alignment.centerRight,
          children: [
            Positioned.fill(
              child: CupertinoTextField(
                cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                controller: widget.controller,
                focusNode: _focus,
                decoration: BoxDecoration(
                  color: c.bg,
                  border: Border.all(color: focused ? c.brand : c.border, width: k),
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                  boxShadow: focused
                      ? [BoxShadow(color: mix(c.brand, 0.12, const Color(0x00000000)), spreadRadius: 3 * k)]
                      : null,
                ),
                padding: EdgeInsets.only(left: 10 * k, right: hasText ? 30 * k : 10 * k),
                style: textStyle,
                placeholder: '搜索日志',
                placeholderStyle: placeholderStyle,
                cursorColor: c.brand,
                textInputAction: TextInputAction.search,
                autocorrect: false,
                enableSuggestions: platformEnableSuggestions(),
              ),
            ),
            if (hasText)
              TouchHitPad(
                minWidth: 36,
                minHeight: 36,
                child: Semantics(
                  container: true,
                  button: true,
                  label: '清除搜索',
                  excludeSemantics: true,
                  onTap: widget.controller.clear,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: widget.controller.clear,
                    child: Padding(
                      padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 6 * k),
                      child: TapIconView(TapIcon.x, size: 13.5 * k, color: c.mutedFg),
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
