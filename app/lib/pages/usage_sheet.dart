// 用量統計：讀後端彙整的各 CLI 本機紀錄（`GET /usage?days=30&tz=`）。第一次統計要掃描整份紀錄，可能要幾秒；重新統計時保留
// 目前的畫面，只降低不透明度。對應 web/src/UsageSheet.tsx，樣式照 usage.css；數字照網頁端手機版量的
// （app/tool/spec/pages.mjs 的 usage 情境）。「会话用量」（session_usage_sheet.dart）沿用這裡的合計卡、清單與細長條。
import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';

import '../api/api.dart';
import '../api/models.dart' show Session;
import '../logic/agent_kinds.dart';
import '../logic/model_prices.dart' show PriceStatus, normalizePriceSource, pricesLine;
import '../logic/servers.dart' show serverIcon;
import '../logic/usage.dart';
import '../state/workspace.dart';
import '../theme/theme.dart';
import '../ui/charts/chart_legend.dart';
import '../ui/charts/chart_table.dart';
import '../ui/charts/column_chart.dart';
import '../ui/context_menu.dart';
import '../ui/controls.dart';
import '../ui/form.dart' show TapSwitch, cssPx, Disclosure, ModeTabs;
import '../ui/icon.dart';
import '../ui/key_focus.dart';
import '../ui/metric_cards.dart';
import '../ui/sheet.dart';
import '../ui/ui_scale.dart';
import 'session/inspector_parts.dart' show InspIconButton;
import 'settings/parts.dart' show SettingRow, SettingSwitch, SettingsSection, SettingsSeg, setX;

/// 預設統計範圍（天）。
const _defaultRange = 30;
const _modelLimit = 6;
const _projectLimit = 6;
const _sessionLimit = 8;

/// 顯示花費（依 API 標價估算）或 token 數。
enum UsageMetric { cost, tokens }

double _costOf(UsageTokens item) => item.costUsd ?? 0;

/// 輸入的暖灰（從主題衍生）與輸出的品牌色，統一跟隨目前主題配色。
Color usageInput(BuildContext context) {
  final c = TapTheme.colorsOf(context);
  return mix(c.fg2, 0.55, c.surface);
}

Color usageOutput(BuildContext context) => TapTheme.colorsOf(context).brand;

/// 「3小時」補成「3小时前」；剛剛與日期照原樣（UsageSheet.tsx 的 ago，跟 usage.ts 的 timeAgo 一樣）。
String _ago(int at, int now) => timeAgo(at, now);

/// 打開用量統計（會話欄底下、搜尋的「用量统计」或設定搜尋「价格」）：支援查看本機或經中轉連接的伺服器。
/// [scrollToPrices] 為 true 時，載入後自動捲動定位至「模型价格」區塊。
Future<void> showUsageSheet(
  BuildContext context, {
  required ServerSpace space,
  Workspace? workspace,
  bool scrollToPrices = false,
  ValueChanged<String>? onOpenSession,
}) {
  final navigator = Navigator.of(context);
  final base = ModalRoute.of(context);
  final relayName = space.relay == null ? null : (space.remote?.name ?? space.server.name).trim();
  final liveTitle = ValueNotifier(relayName != null && relayName.isNotEmpty ? '用量统计 · $relayName' : '用量统计');
  return showSheet<void>(
    context,
    title: liveTitle.value,
    liveTitle: liveTitle,
    wide: true,
    builder: (context) => UsageSheet(
      space: space,
      workspace: workspace,
      scrollToPrices: scrollToPrices,
      liveTitle: liveTitle,
      onOpenSession: onOpenSession == null
          ? null
          : (id) {
              navigator.popUntil((route) => route == base || route.isFirst);
              onOpenSession(id);
            },
    ),
  ).whenComplete(liveTitle.dispose);
}

/// 用量報告的快取（照伺服器與天數，最多保留最近 8 筆）：關掉再打開面板時先顯示上次的數字，同時在背景更新（網頁端 TanStack Query 的快取）。
const _maxUsageReports = 8;
final _reports = <String, UsageReport>{};

void clearUsageReportCache() => _reports.clear();

UsageReport? _readCachedReport(String key) {
  final hit = _reports.remove(key);
  if (hit != null) _reports[key] = hit;
  return hit;
}

void _writeCachedReport(String key, UsageReport report) {
  _reports.remove(key);
  _reports[key] = report;
  while (_reports.length > _maxUsageReports) {
    _reports.remove(_reports.keys.first);
  }
}

class UsageSheet extends StatefulWidget {
  const UsageSheet({
    super.key,
    required this.space,
    this.workspace,
    this.now,
    this.scrollToPrices = false,
    this.liveTitle,
    this.onOpenSession,
  });

  final ServerSpace space;

  /// 提供時，若有在線的中轉伺服器，頂部可切換查看該中轉伺服器的用量與模型價格。
  final Workspace? workspace;

  /// 測試用：固定「現在」（相對時間）。
  final int? now;

  /// 開啟後自動捲動定位到「模型价格」區塊（從設定搜尋或命令面板搜尋「价格」進入時）。
  final bool scrollToPrices;

  final ValueNotifier<String>? liveTitle;

  /// 點選「花费最多的会话」中的「打开会话」時跳轉至對應會話。
  final ValueChanged<String>? onOpenSession;

  @override
  State<UsageSheet> createState() => _UsageSheetState();
}

class _UsageSheetState extends State<UsageSheet> {
  late ServerSpace _space = widget.space;
  var _days = _defaultRange;
  UsageReport? _report;
  var _loading = false;
  String _error = '';
  int _epoch = 0;

  /// 花費照哪一份價格算（本頁「模型价格」區塊）；更早的後端沒有 `/prices` 接口，不顯示該區塊且說明裡不寫是哪一份。
  String _basis = pricesBasis(null);
  PriceStatus? _priceStatus;
  String? _priceError;
  var _pricesSupported = false;
  var _scrolledToPrices = false;
  final _pricesKey = GlobalKey();

  String get _key => _space.relay != null ? 'relay:${_space.relay}' : _space.server.id;

  String get _cacheKey => '$_key:$_days';

  bool get _canQueryPrices => _space.capabilities.isEmpty || _space.capabilities['prices'] == true;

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
    _initForSpace(_space);
  }

  void _pickSpace(ServerSpace next) {
    if (identical(next, _space)) return;
    _epoch++;
    final relayName = next.relay == null ? null : (next.remote?.name ?? next.server.name).trim();
    widget.liveTitle?.value = relayName != null && relayName.isNotEmpty ? '用量统计 · $relayName' : '用量统计';
    setState(() {
      _space = next;
      _initForSpace(next);
    });
  }

  void _pickDays(int days) {
    if (days == _days) return;
    _epoch++;
    setState(() {
      _days = days;
      _report = _readCachedReport(_cacheKey) ?? _report;
      _error = '';
    });
    unawaited(_load());
  }

  void _initForSpace(ServerSpace target) {
    _report = _readCachedReport(_cacheKey);
    _error = '';
    _basis = pricesBasis(null);
    _priceStatus = null;
    _priceError = null;
    _pricesSupported = target.capabilities['prices'] == true;
    unawaited(_load());
    if (_canQueryPrices) unawaited(_loadPrices());
  }

  Future<void> _load() async {
    final epoch = _epoch;
    final target = _space;
    final days = _days;
    final cacheKey = _cacheKey;
    setState(() {
      _loading = true;
      _error = '';
    });
    final tz = DateTime.now().timeZoneOffset.inMinutes;
    try {
      final json = await target.api.get<Map<String, dynamic>>('/usage?days=$days&tz=$tz');
      if (!mounted || epoch != _epoch) return;
      final report = UsageReport.fromJson(json);
      _writeCachedReport(cacheKey, report);
      setState(() => _report = report);
      _scheduleScrollToPrices();
    } on ApiError catch (failure) {
      if (mounted && epoch == _epoch) {
        setState(() => _error = failure.message);
        _scheduleScrollToPrices();
      }
    } finally {
      if (mounted && epoch == _epoch) setState(() => _loading = false);
    }
  }

  Future<void> _loadPrices() async {
    final epoch = _epoch;
    final target = _space;
    try {
      final status = await target.api.get<Map<String, dynamic>>('/prices');
      if (mounted && epoch == _epoch) {
        setState(() {
          _pricesSupported = true;
          _priceError = null;
          _priceStatus = PriceStatus.fromJson(status);
          _basis = pricesBasis(status, widget.now);
        });
        _scheduleScrollToPrices();
      }
    } on ApiError catch (error) {
      if (!mounted || epoch != _epoch) return;
      if (error.status == 404) {
        // 舊的後端沒有這個接口：不顯示「模型价格」段，說明裡不寫照哪一份價格。
        setState(() => _pricesSupported = false);
      } else {
        setState(() {
          _pricesSupported = true;
          _priceError = error.message;
        });
        _scheduleScrollToPrices();
      }
    }
  }

  void _onPricesUpdated(int epoch, Map<String, dynamic> status, {bool reloadUsage = true}) {
    if (!mounted || epoch != _epoch) return;
    setState(() {
      _pricesSupported = true;
      _priceError = null;
      _priceStatus = PriceStatus.fromJson(status);
      _basis = pricesBasis(status, widget.now);
    });
    if (reloadUsage) unawaited(_load());
  }

  void _scheduleScrollToPrices() {
    if (!widget.scrollToPrices || _scrolledToPrices || (_report == null && _error.isEmpty) || !_pricesSupported) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _scrolledToPrices) return;
      final target = _pricesKey.currentContext;
      if (target == null) return;
      _scrolledToPrices = true;
      unawaited(
        Scrollable.ensureVisible(target, duration: const Duration(milliseconds: 220), curve: tapEase, alignment: 0.15),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final report = _report;
    final k = cssPx(context);
    final bottom = UiScale.mobileOf(context) ? MediaQuery.paddingOf(context).bottom : 0.0;
    final spaces = _availableSpaces;
    final currentEpoch = _epoch;
    final pricesWidget = _pricesSupported
        ? KeyedSubtree(
            key: _pricesKey,
            child: UsageModelPrices(
              key: ValueKey(_key),
              api: _space.api,
              status: _priceStatus,
              readError: _priceError,
              now: widget.now,
              onChanged: (status) => _onPricesUpdated(currentEpoch, status),
              onConfigChanged: (status) => _onPricesUpdated(currentEpoch, status, reloadUsage: false),
            ),
          )
        : null;
    final Widget content;
    if (report != null) {
      content = Usage(
        report: report,
        days: _days,
        onPickDays: _pickDays,
        loading: _loading,
        error: _error,
        basis: _basis,
        onReload: _load,
        now: widget.now,
        pricesSection: pricesWidget,
        knownSessions: _space.sessions,
        onOpenSession: widget.onOpenSession,
      );
    } else if (_error.isNotEmpty) {
      content = pricesWidget == null
          ? UsageState.error(error: _error, onRetry: _load)
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                UsageState.error(error: _error, onRetry: _load),
                pricesWidget,
              ],
            );
    } else {
      content = const UsageState.loading();
    }
    final body = spaces.length > 1
        ? Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: EdgeInsets.only(top: 12 * k),
                child: _UsageServerPicker(spaces: spaces, current: _space, onPick: _pickSpace),
              ),
              content,
            ],
          )
        : content;
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(20 * k, 0, 20 * k, 20 * k + bottom),
      child: DefaultTextStyle.merge(
        style: const TextStyle(leadingDistribution: TextLeadingDistribution.even),
        child: body,
      ),
    );
  }
}

/// 用量統計頁頂部的伺服器選擇器（僅在有已連接中轉伺服器時顯示）：與設定頁 `ServerPicker` 相同互動，可切換查看並同步中轉伺服器的價格。
class _UsageServerPicker extends StatelessWidget {
  const _UsageServerPicker({required this.spaces, required this.current, required this.onPick});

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
        label: '查看哪台服务器的用量与模型价格',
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

/// 用量頁說明裡括號的那一段：花費照哪一份價格算的（web/src/modelPrices.ts 的 pricesBasis，`/prices`）。更早的後端沒有
/// `/prices`，不寫是哪一份。
String pricesBasis(Map<String, dynamic>? status, [int? now]) {
  if (status == null) return '含缓存读写与快速模式';
  final at = status['syncedAt'];
  final which = status['synced'] == true
      ? '价格同步于 ${at is num ? versionTime(at.toInt(), now ?? DateTime.now().millisecondsSinceEpoch) : ''}'
      : '内置价格，${status['builtinDate'] is String ? status['builtinDate'] : ''} 核对';
  return '$which，含缓存读写与快速模式';
}

/// 「11月10日 09:30」，不是今年的前面加年（web/src/updateNotice.ts 的 versionTime）。
String versionTime(int at, int now) {
  final date = DateTime.fromMillisecondsSinceEpoch(at);
  String pad(int value) => value.toString().padLeft(2, '0');
  final year = date.year == DateTime.fromMillisecondsSinceEpoch(now).year ? '' : '${date.year}年';
  return '$year${date.month}月${date.day}日 ${pad(date.hour)}:${pad(date.minute)}';
}

/// 讀取中、讀不到（`.usage-state`）：置中、上 40 下 32 的留白；讀不到時一塊錯誤與「重试」。
class UsageState extends StatelessWidget {
  const UsageState.loading({super.key}) : error = null, onRetry = null;

  const UsageState.error({super.key, required String this.error, required Future<void> Function() this.onRetry});

  final String? error;
  final Future<void> Function()? onRetry;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(12 * k, 40 * k, 12 * k, 32 * k),
      child: Column(
        spacing: 8 * k,
        children: error != null
            ? [
                FormError(error!),
                TapButton(
                  label: '重试',
                  icon: TapIcon.rotateCw,
                  iconSize: 14 * k,
                  gap: 6,
                  small: true,
                  onPressed: () => unawaited(onRetry!()),
                ),
              ]
            : [
                Spinner(size: 18 * k, color: c.mutedFg),
                Text('正在统计用量…', style: TapText.sans(12.0714, height: 18.1071, color: c.fg2)),
                Text(
                  '第一次需要读取本机的会话记录，可能要几秒。',
                  textAlign: TextAlign.center,
                  style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg),
                ),
              ],
      ),
    );
  }
}

/// 還沒有用量（`.usage-empty`）：淡底的框，品牌色的圖示，一行說明與小字。
class UsageEmpty extends StatelessWidget {
  const UsageEmpty({super.key, required this.text, required this.note});

  final String text;
  final String note;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.symmetric(vertical: 28 * k, horizontal: 12 * k),
      decoration: BoxDecoration(
        color: c.surface,
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
      ),
      child: Column(
        spacing: 8 * k,
        children: [
          TapIconView(TapIcon.chartColumn, size: 20 * k, color: c.brand),
          Text(
            text,
            textAlign: TextAlign.center,
            style: TapText.sans(12.0714, height: 18.1071, color: c.fg2),
          ),
          Text(
            note,
            textAlign: TextAlign.center,
            style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg),
          ),
        ],
      ),
    );
  }
}

/// 上面那一行（`.usage-meta`）：左邊範圍或會話名稱，右邊 26 見方的「重新统计」（統計中轉圈）。
class UsageMeta extends StatelessWidget {
  const UsageMeta({super.key, required this.text, required this.loading, required this.onReload});

  final String text;
  final bool loading;
  final VoidCallback onReload;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return SizedBox(
      height: 26 * k,
      child: Row(
        spacing: 8 * k,
        children: [
          Expanded(
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TapText.sans(
                11.1429,
                height: 16.7143,
                color: c.mutedFg,
              ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
            ),
          ),
          // `.icon-button.is-small`：按著時 --muted 的底、--fg 的圖示（`.icon-button:active`，以前按著不變色）；統計中
          // 按不下（`disabled`），淡到 0.4、轉圈。
          TouchHitPad(
            minWidth: 36,
            minHeight: 36,
            child: InspIconButton(
              icon: TapIcon.rotateCw,
              label: '重新统计',
              small: true,
              size: 14,
              busy: loading,
              onTap: loading ? null : onReload,
            ),
          ),
        ],
      ),
    );
  }
}

/// 一張 Bento 合計卡（`.usage-total`）：頂部圖示與標籤、大號粗體等寬數字、副標，底部可選貼邊趨勢面積 Sparkline。
/// 提供 [onTap] 時可點選切換統計區間，並以柔和品牌框線標示目前選中區間；窄屏下自動收斂字寬避免折斷。
class UsageTotal extends StatelessWidget {
  const UsageTotal({
    super.key,
    required this.label,
    required this.value,
    this.note,
    this.icon,
    this.series = const [],
    this.accent,
    this.selected = false,
    this.onTap,
  });

  final String label;
  final String value;
  final String? note;
  final TapIcon? icon;
  final List<double> series;
  final Color? accent;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final dark = TapTheme.of(context).dark;
    if (onTap == null) {
      return KpiSparkCard(
        icon: icon,
        label: label,
        value: value,
        note: note,
        series: series,
        accent: accent,
        sparkHeight: 22,
        compact: true,
      );
    }
    final padX = (touch ? 8 : 10) * k;
    final padTop = (touch ? 7.5 : 9) * k;
    final hasSpark = series.isNotEmpty;
    final padBottom = hasSpark ? 3 * k : (touch ? 7.5 : 9) * k;
    final numSize = touch ? 16.5 : 18.5714;
    final radius = TapSizes.radiusMd * k;
    final lineAccent = accent ?? c.brand;
    final card = AnimatedContainer(
      duration: TapMotion.fast,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: selected ? mix(c.brand, dark ? 0.12 : 0.06, c.panelBg) : c.panelBg,
        border: Border.all(color: selected ? mix(c.brand, 0.72, c.border) : c.border, width: k),
        borderRadius: BorderRadius.circular(radius),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(padX, padTop, padX, padBottom),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  spacing: 4 * k,
                  children: [
                    if (icon != null) TapIconView(icon!, size: 12.5 * k, color: selected ? c.brand : c.mutedFg),
                    Expanded(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Text(
                          label,
                          maxLines: 1,
                          softWrap: false,
                          style: TapText.sans(
                            11.1429,
                            height: 15.5,
                            weight: selected ? FontWeight.w600 : FontWeight.w500,
                            color: selected ? c.brand : c.mutedFg,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
                SizedBox(height: 3 * k),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(
                    value,
                    maxLines: 1,
                    softWrap: false,
                    style: TapText.sans(
                      numSize,
                      height: numSize * 1.18,
                      weight: FontWeight.w700,
                      color: c.fg,
                      letterSpacing: -0.02 * numSize,
                    ).copyWith(fontFeatures: metricTabular),
                  ),
                ),
                if (note != null && note!.isNotEmpty) ...[
                  SizedBox(height: 2 * k),
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Text(
                      note!,
                      maxLines: 1,
                      softWrap: false,
                      style: TapText.sans(10.6786, height: 15.5, color: c.fg2).copyWith(fontFeatures: metricTabular),
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (hasSpark) Sparkline(values: series, color: lineAccent, height: 22),
        ],
      ),
    );
    return FocusTap(
      onTap: onTap,
      radius: radius,
      unit: k,
      child: Semantics(
        container: true,
        button: true,
        selected: selected,
        label: '$label $value${note != null && note!.isNotEmpty ? '，$note' : ''}',
        onTap: onTap,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: onTap, child: card),
        ),
      ),
    );
  }
}

/// 一個區塊（`.usage-section`）：收進統一 Bento 圓角卡片容器，頂部小圖示＋標題（12.07×600）與右側輔助欄，底下間隔 10。
class UsageSection extends StatelessWidget {
  const UsageSection({super.key, required this.title, this.icon, this.trailing, required this.children});

  final String title;
  final TapIcon? icon;
  final Widget? trailing;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final titleText = Semantics(
      header: true,
      child: Text(
        title,
        style: TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w600, color: c.fg),
      ),
    );
    final heading = icon == null
        ? titleText
        : Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 6 * k,
            children: [
              TapIconView(icon!, size: 13.5 * k, color: c.mutedFg),
              titleText,
            ],
          );
    return BentoCard(
      padding: EdgeInsets.fromLTRB(12 * k, 11 * k, 12 * k, 12 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10 * k,
        children: [
          if (trailing == null)
            heading
          else
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              spacing: 10 * k,
              children: [heading, const Spacer(), trailing!],
            ),
          ...children,
        ],
      ),
    );
  }
}

/// 清單的一列（`.usage-row`）：名稱（照自己的寬，太長時讓出位置、省略）、說明（剩下的寬，省略）、最右邊的值；照基線對齊、
/// 間隔 8。CSS 的 `flex: 0 1 auto` 加 `flex: 1 1 0`：名稱先拿夠，說明拿剩下的。
class UsageLine extends StatelessWidget {
  const UsageLine({
    super.key,
    required this.name,
    this.meta,
    required this.value,
    this.mono = false,
    this.metaRight = false,
    this.valueWidth,
  });

  final String name;
  final String? meta;
  final String value;
  final bool mono;

  /// 說明靠右（token 構成的比例）。
  final bool metaRight;

  /// 值至少多寬、靠右（token 構成：44×縮放）。
  final double? valueWidth;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final nameStyle = mono
        ? TapText.mono(11.6071, height: 17.4107, weight: FontWeight.w500, color: c.fg)
        : TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w500, color: c.fg);
    final metaStyle = TapText.sans(
      10.6786,
      height: 16.0179,
      color: c.mutedFg,
    ).copyWith(fontFeatures: metaRight ? const [FontFeature.tabularFigures()] : null);
    final valueStyle = TapText.sans(
      11.6071,
      height: 17.4107,
      weight: FontWeight.w500,
      color: c.fg2,
    ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
    return LayoutBuilder(
      builder: (context, box) {
        double width(String text, TextStyle style) {
          final painter = TextPainter(
            text: TextSpan(text: text, style: style),
            textDirection: TextDirection.ltr,
            maxLines: 1,
          )..layout();
          final result = painter.width;
          painter.dispose();
          return result;
        }

        final valueBox = math.max(width(value, valueStyle), valueWidth ?? 0);
        final gaps = (meta != null ? 2 : 1) * 8 * k;
        final room = math.max(0.0, box.maxWidth - valueBox - gaps);
        final nameBox = math.min(width(name, nameStyle).ceilToDouble(), room);
        return Row(
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          spacing: 8 * k,
          children: [
            SizedBox(
              width: nameBox,
              child: Text(name, maxLines: 1, softWrap: false, overflow: TextOverflow.ellipsis, style: nameStyle),
            ),
            if (meta != null)
              Expanded(
                child: Text(
                  meta!,
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.ellipsis,
                  textAlign: metaRight ? TextAlign.right : TextAlign.left,
                  style: metaStyle,
                ),
              )
            else
              const Spacer(),
            SizedBox(
              width: valueBox,
              child: Text(value, maxLines: 1, softWrap: false, textAlign: TextAlign.right, style: valueStyle),
            ),
          ],
        );
      },
    );
  }
}

/// 一列底下的小字（`.usage-row-foot`）：上面隔 1，省略。
class UsageFoot extends StatelessWidget {
  const UsageFoot(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return Padding(
      padding: EdgeInsets.only(top: 1 * cssPx(context)),
      child: Text(
        text,
        maxLines: 1,
        softWrap: false,
        overflow: TextOverflow.ellipsis,
        style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg),
      ),
    );
  }
}

/// 細長條（`.usage-meter`）：4 高、跟隨 [metricPalette] 軌道色與膠囊圓角，長度照 [share]（0–1，至少 2）。
class UsageMeter extends StatelessWidget {
  const UsageMeter({super.key, required this.share, this.show = true});

  final double share;

  /// 是 false 時只有底（token 構成裡是 0 的那一種）。
  final bool show;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final track = metricPalette(context).track;
    return Padding(
      padding: EdgeInsets.only(top: 5 * k),
      child: Container(
        height: 4 * k,
        decoration: BoxDecoration(color: track, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
        clipBehavior: Clip.antiAlias,
        alignment: Alignment.centerLeft,
        child: show
            ? LayoutBuilder(
                builder: (context, box) => Container(
                  width: math.max(2 * k, box.maxWidth * share.clamp(0, 1)),
                  decoration: BoxDecoration(
                    color: usageOutput(context),
                    borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                  ),
                ),
              )
            : null,
      ),
    );
  }
}

/// 「显示全部 N 项」「收起」（`.text-button.usage-more`）：靠左、往左多 8。
class UsageMore extends StatelessWidget {
  const UsageMore({super.key, required this.total, required this.open, required this.onToggle});

  final int total;
  final bool open;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) => Align(
    alignment: Alignment.centerLeft,
    child: Transform.translate(
      offset: Offset(-8 * cssPx(context), 0),
      child: TouchHitPad(
        minWidth: 36,
        minHeight: 36,
        child: TapTextButton(
          label: open ? '收起' : '显示全部 $total 项',
          size: 11.6071,
          height: 28 * 13 / 14,
          onPressed: onToggle,
        ),
      ),
    ),
  );
}

/// 用量統計的內容。
class Usage extends StatefulWidget {
  const Usage({
    super.key,
    required this.report,
    this.days = _defaultRange,
    this.onPickDays,
    required this.loading,
    required this.error,
    required this.basis,
    required this.onReload,
    this.now,
    this.pricesSection,
    this.knownSessions = const [],
    this.onOpenSession,
  });

  final UsageReport report;
  final int days;
  final ValueChanged<int>? onPickDays;
  final bool loading;
  final String error;

  /// 花費照哪一份價格算的（說明裡括號的那一段）。
  final String basis;
  final Future<void> Function() onReload;
  final int? now;

  /// 「模型价格」區塊（後端支援 `/prices` 時顯示於用量統計頁內）。
  final Widget? pricesSection;

  /// 該伺服器目前的會話清單，供「花费最多的会话」匹配並直跳會話。
  final List<Session> knownSessions;

  /// 打開對應會話。
  final ValueChanged<String>? onOpenSession;

  @override
  State<Usage> createState() => _UsageState();
}

class _UsageState extends State<Usage> {
  UsageMetric? _metric;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final report = widget.report;
    final days = widget.days;
    final series = dailySeries(from: report.from, to: report.to, days: report.days);
    final periodTotals = switch (days) {
      1 => report.today,
      7 => report.week,
      _ => report.month,
    };
    final used =
        totalTokens(periodTotals) > 0 ||
        report.byModel.isNotEmpty ||
        report.sessions.isNotEmpty ||
        series.any((point) => totalTokens(point) > 0);
    final priced = report.month.costUsd != null || report.week.costUsd != null || report.today.costUsd != null;
    final shown = priced ? (_metric ?? UsageMetric.cost) : UsageMetric.tokens;
    final dim = widget.loading ? 0.55 : 1.0;
    Widget faded(Widget child) => AnimatedOpacity(opacity: dim, duration: TapMotion.fast, child: child);
    final note = StringBuffer('token 数含缓存读写，日期按本机时区。');
    if (priced) {
      note.write('花费按 API 标价逐条估算（${widget.basis}），订阅方案实际并不按 token 收费${report.costPartial ? '；部分模型不在价格表中，未计入花费' : ''}。');
    }
    final rangeLabel = days == 1
        ? '今天 · ${shortDate(report.to)}'
        : '近 ${series.isNotEmpty ? series.length : days} 天 · ${shortDate(report.from)} – ${shortDate(report.to)}';
    // `.usage`：上面 10、區塊間隔 18；`.usage-meta` 下面收 10（下一塊隔 8），註解往上收 8（隔 10），「花费／Token」下面多 10。
    final blocks = <(double, Widget)>[
      (0, UsageMeta(text: rangeLabel, loading: widget.loading, onReload: () => unawaited(widget.onReload()))),
      if (widget.error.isNotEmpty) (8, faded(FormError(widget.error))),
      if (priced)
        (
          widget.error.isNotEmpty ? 18 : 8,
          faded(
            Align(
              alignment: Alignment.centerLeft,
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: 260 * k),
                child: ModeTabs<UsageMetric>(
                  label: '显示',
                  tabs: const [(UsageMetric.cost, '花费'), (UsageMetric.tokens, 'Token')],
                  value: shown,
                  onSelect: (metric) => setState(() => _metric = metric),
                ),
              ),
            ),
          ),
        ),
      (
        priced ? 16 : (widget.error.isNotEmpty ? 14 : 8),
        faded(
          _Totals(report: report, series: series, metric: shown, selectedDays: days, onPickDays: widget.onPickDays),
        ),
      ),
      (8, faded(Text(note.toString(), style: TapText.sans(10.6786, height: 17.0857, color: c.mutedFg)))),
      if (used) ...[
        if (series.isNotEmpty) (14, faded(DailyChart(series: series, today: report.to, metric: shown))),
        // `.usage-lists`：手機一欄（隔 14）；寬度 768 起按模型、按项目左右兩欄（各一半、隔 16）。
        if (UiScale.mobileOf(context)) ...[
          (14, faded(_ModelList(models: report.byModel, metric: shown))),
          (14, faded(_ProjectList(projects: report.byProject, metric: shown))),
        ] else
          (
            14,
            faded(
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 16 * k,
                children: [
                  Expanded(
                    child: _ModelList(models: report.byModel, metric: shown),
                  ),
                  Expanded(
                    child: _ProjectList(projects: report.byProject, metric: shown),
                  ),
                ],
              ),
            ),
          ),
        (
          14,
          faded(
            _SessionList(
              sessions: report.sessions,
              now: widget.now ?? report.generatedAt,
              metric: shown,
              knownSessions: widget.knownSessions,
              onOpenSession: widget.onOpenSession,
            ),
          ),
        ),
      ] else
        (
          14,
          faded(
            UsageEmpty(
              text: '${days == 1 ? '今天' : '近 $days 天'}还没有 ${cliNames(' 或 ')} 的用量记录。',
              note: '仅读取各 CLI 保存于执行机器上的会话记录。',
            ),
          ),
        ),
      if (widget.pricesSection case final prices?) (14, prices),
    ];
    return Padding(
      padding: EdgeInsets.only(top: 10 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (gap, child) in blocks) ...[if (gap > 0) SizedBox(height: gap * k), child],
        ],
      ),
    );
  }
}

const _periods = [(1, 'today', '今天'), (7, 'week', '近 7 天'), (30, 'month', '近 30 天')];

class _Totals extends StatelessWidget {
  const _Totals({
    required this.report,
    required this.series,
    required this.metric,
    required this.selectedDays,
    this.onPickDays,
  });

  final UsageReport report;
  final List<DailyPoint> series;
  final UsageMetric metric;
  final int selectedDays;
  final ValueChanged<int>? onPickDays;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final isCost = metric == UsageMetric.cost;
    double pointOf(DailyPoint d) => isCost ? _costOf(d) : totalTokens(d).toDouble();
    final monthValues = [for (final d in series) pointOf(d)];
    final weekValues = monthValues.length > 7 ? monthValues.sublist(monthValues.length - 7) : monthValues;

    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8 * k,
        children: [
          for (final (days, key, label) in _periods)
            Expanded(
              child: Builder(
                builder: (context) {
                  final amount = switch (key) {
                    'today' => report.today,
                    'week' => report.week,
                    _ => report.month,
                  };
                  final tokens = totalTokens(amount);
                  final icon = switch (key) {
                    'today' => TapIcon.clock,
                    'week' => TapIcon.activity,
                    _ => TapIcon.calendarClock,
                  };
                  final spark = switch (key) {
                    'today' => const <double>[],
                    'week' => weekValues.length >= 2 ? weekValues : const <double>[],
                    _ => monthValues.length >= 2 ? monthValues : const <double>[],
                  };
                  final accent = c.brand;
                  final selected = selectedDays == days;
                  final onTap = onPickDays == null ? null : () => onPickDays!(days);
                  return isCost
                      ? UsageTotal(
                          icon: icon,
                          label: label,
                          value: formatUsd(_costOf(amount)),
                          note: '${formatTokens(tokens)} tokens',
                          series: spark,
                          accent: accent,
                          selected: selected,
                          onTap: onTap,
                        )
                      : UsageTotal(
                          icon: icon,
                          label: label,
                          value: formatTokens(tokens),
                          note: amount.costUsd != null ? '约 ${formatUsd(amount.costUsd!)}' : null,
                          series: spark,
                          accent: accent,
                          selected: selected,
                          onTap: onTap,
                        );
                },
              ),
            ),
        ],
      ),
    );
  }
}

/// 每天兩段堆疊：底下是輸入、上面是輸出（都不含快取）；花費模式每天一根。點、拖或方向鍵選一天看明細。
class DailyChart extends StatefulWidget {
  const DailyChart({super.key, required this.series, required this.today, required this.metric});

  final List<DailyPoint> series;
  final String today;
  final UsageMetric metric;

  @override
  State<DailyChart> createState() => _DailyChartState();
}

class _DailyChartState extends State<DailyChart> {
  int? _picked;
  var _open = false;

  @override
  void didUpdateWidget(covariant DailyChart oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.series.length != widget.series.length || oldWidget.today != widget.today) {
      _picked = null;
    }
  }

  String _label(DailyPoint day) => day.date == widget.today ? '今天' : shortDate(day.date);

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final series = widget.series;
    final last = series.length - 1;
    final index = (_picked ?? last).clamp(0, last);
    final point = series[index];
    final cost = widget.metric == UsageMetric.cost;
    final ceiling = niceCeiling(
      series.fold<double>(0, (most, day) => math.max(most, cost ? _costOf(day) : (day.input + day.output).toDouble())),
    );
    final readout = TapText.sans(11.1429, height: 16.7143, color: c.mutedFg);
    final strong = readout.copyWith(
      color: c.fg,
      fontWeight: tapWeight(FontWeight.w600),
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    Widget part(List<Widget> children) => Row(mainAxisSize: MainAxisSize.min, spacing: 4 * k, children: children);
    // 讀螢幕的說法（`aria-valuetext`）：那一天與它的花費或輸入、輸出。
    String describe(DailyPoint day) => cost
        ? '${_label(day)}：花费 ${formatUsd(_costOf(day))}'
        : '${_label(day)}：输入 ${formatTokens(day.input)}，输出 ${formatTokens(day.output)}';
    return UsageSection(
      title: cost ? '每日花费' : '每日输入与输出',
      icon: TapIcon.chartColumn,
      trailing: cost
          ? null
          : ChartLegend(entries: [legendEntry(usageInput(context), '输入'), legendEntry(usageOutput(context), '输出')]),
      children: [
        // 選中那天的明細（`.usage-readout`）：數值是重點，名稱退後。
        Semantics(
          liveRegion: true,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 20 * 13 / 14),
            child: Wrap(
              spacing: 12 * k,
              runSpacing: 2 * k,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(point.date == widget.today ? '${shortDate(point.date)} 今天' : shortDate(point.date), style: strong),
                part([
                  LegendMark(color: usageInput(context), line: true),
                  Text('输入', style: readout),
                  Text(formatTokens(point.input), style: strong),
                ]),
                part([
                  LegendMark(color: usageOutput(context), line: true),
                  Text('输出', style: readout),
                  Text(formatTokens(point.output), style: strong),
                ]),
                part([
                  Text('缓存', style: readout),
                  Text(formatTokens(point.cacheRead + point.cacheWrite), style: strong),
                ]),
                if (point.costUsd != null)
                  part([Text('花费', style: readout), Text(formatUsd(point.costUsd!), style: strong)]),
              ],
            ),
          ),
        ),
        BucketColumnChart(
          count: series.length,
          segments: (position) {
            final day = series[position];
            return cost
                ? [(value: _costOf(day), color: c.brandFill)]
                : [
                    (value: day.output.toDouble(), color: usageOutput(context)),
                    (value: day.input.toDouble(), color: usageInput(context)),
                  ];
          },
          ceiling: ceiling,
          ceilingLabel: cost ? formatUsd(ceiling) : formatTokens(ceiling),
          selected: index,
          onSelect: (next) => setState(() => _picked = next),
          semanticsLabel: cost ? '每日花费' : '每日输入与输出',
          describe: (position) => describe(series[position]),
          // 刻度（`.usage-axis`）：每 7 天一個，從今天往回數；今天靠右。
          ticks: [for (var tick = last; tick >= 0; tick -= 7) tick],
          tickLabel: (position) => _label(series[position]),
        ),
        Disclosure(
          summary: '每日明细',
          open: _open,
          onToggle: () => setState(() => _open = !_open),
          child: ChartTable(
            columns: [
              chartColumn('日期', left: true),
              for (final title in ['输入', '输出', '缓存', '费用']) chartColumn(title),
            ],
            rows: [
              for (final day in series.reversed)
                [
                  _label(day),
                  formatTokens(day.input),
                  formatTokens(day.output),
                  formatTokens(day.cacheRead + day.cacheWrite),
                  day.costUsd != null ? formatUsd(day.costUsd!) : '—',
                ],
            ],
          ),
        ),
      ],
    );
  }
}

class _ModelList extends StatefulWidget {
  const _ModelList({required this.models, required this.metric});

  final List<UsageModel> models;
  final UsageMetric metric;

  @override
  State<_ModelList> createState() => _ModelListState();
}

class _ModelListState extends State<_ModelList> {
  var _open = false;

  @override
  Widget build(BuildContext context) {
    final cost = widget.metric == UsageMetric.cost;
    double value(UsageModel model) => cost ? _costOf(model) : totalTokens(model).toDouble();
    final sorted = [...widget.models]
      ..sort((a, b) {
        if (cost) {
          final order = _costOf(b).compareTo(_costOf(a));
          if (order != 0) return order;
        }
        return totalTokens(b).compareTo(totalTokens(a));
      });
    if (sorted.isEmpty) return const SizedBox();
    final max = value(sorted.first);
    final k = cssPx(context);
    return UsageSection(
      title: '按模型',
      icon: TapIcon.sparkles,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 9 * k,
          children: [
            for (final model in _open ? sorted : sorted.take(_modelLimit))
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  UsageLine(
                    name: model.model.isEmpty ? '未知模型' : model.model,
                    mono: true,
                    meta: [
                      agentNameOf(model.agent),
                      '${formatCount(model.messages)} 次回复',
                      cost
                          ? '${formatTokens(totalTokens(model))} tokens'
                          : model.costUsd != null
                          ? '约 ${formatUsd(model.costUsd!)}'
                          : '',
                    ].where((part) => part.isNotEmpty).join(' · '),
                    value: cost
                        ? (model.costUsd != null ? formatUsd(model.costUsd!) : '无标价')
                        : formatTokens(totalTokens(model)),
                  ),
                  UsageMeter(share: max > 0 ? value(model) / max : 0),
                ],
              ),
          ],
        ),
        if (sorted.length > _modelLimit)
          UsageMore(total: sorted.length, open: _open, onToggle: () => setState(() => _open = !_open)),
      ],
    );
  }
}

class _ProjectList extends StatefulWidget {
  const _ProjectList({required this.projects, required this.metric});

  final List<UsageProject> projects;
  final UsageMetric metric;

  @override
  State<_ProjectList> createState() => _ProjectListState();
}

class _ProjectListState extends State<_ProjectList> {
  var _open = false;

  @override
  Widget build(BuildContext context) {
    final cost = widget.metric == UsageMetric.cost;
    final rows = mergeProjects(widget.projects);
    if (cost) {
      rows.sort((a, b) {
        final order = (b.costUsd ?? 0).compareTo(a.costUsd ?? 0);
        return order != 0 ? order : b.tokens.compareTo(a.tokens);
      });
    }
    if (rows.isEmpty) return const SizedBox();
    double value(ProjectRow row) => cost ? (row.costUsd ?? 0) : row.tokens.toDouble();
    final max = rows.map(value).reduce(math.max);
    // 同名的目錄才補上上層路徑，其他只留名稱。
    final names = [for (final row in rows) splitPath(row.cwd)];
    final seen = <String>{};
    final repeated = <String>{};
    for (final path in names) {
      if (!seen.add(path.name)) repeated.add(path.name);
    }
    final k = cssPx(context);
    final shown = _open ? rows.length : math.min(rows.length, _projectLimit);
    return UsageSection(
      title: '按项目',
      icon: TapIcon.folder,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 9 * k,
          children: [
            for (var index = 0; index < shown; index++)
              Builder(
                builder: (context) {
                  final row = rows[index];
                  final (:name, :parent) = names[index];
                  // 窄欄位會截掉尾端，金額放前面。
                  final meta = [
                    repeated.contains(name) ? parent : '',
                    cost
                        ? '${formatTokens(row.tokens)} tokens'
                        : row.costUsd != null
                        ? '约 ${formatUsd(row.costUsd!)}'
                        : '',
                    row.agents.map((agent) => agentNameOf(agent)).join(' + '),
                    '${row.sessions} 个会话',
                  ].where((part) => part.isNotEmpty).join(' · ');
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      UsageLine(
                        name: name.isEmpty ? '未知目录' : name,
                        meta: meta,
                        value: cost ? formatUsd(row.costUsd ?? 0) : formatTokens(row.tokens),
                      ),
                      UsageMeter(share: max > 0 ? value(row) / max : 0),
                    ],
                  );
                },
              ),
          ],
        ),
        if (rows.length > _projectLimit)
          UsageMore(total: rows.length, open: _open, onToggle: () => setState(() => _open = !_open)),
      ],
    );
  }
}

class _SessionList extends StatefulWidget {
  const _SessionList({
    required this.sessions,
    required this.now,
    required this.metric,
    this.knownSessions = const [],
    this.onOpenSession,
  });

  final List<UsageSession> sessions;
  final int now;
  final UsageMetric metric;
  final List<Session> knownSessions;
  final ValueChanged<String>? onOpenSession;

  @override
  State<_SessionList> createState() => _SessionListState();
}

class _SessionListState extends State<_SessionList> {
  var _open = false;
  final _expanded = <String>{};

  Session? _matchSession(UsageSession item) {
    Session? fallback;
    for (final s in widget.knownSessions) {
      if (s.agentSessionId == item.sessionId || s.id == item.sessionId) {
        if (s.hiddenAt == null) return s;
        fallback ??= s;
      }
    }
    return fallback;
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final cost = widget.metric == UsageMetric.cost;
    final sorted = [...widget.sessions];
    if (cost) {
      sorted.sort((a, b) {
        final order = _costOf(b).compareTo(_costOf(a));
        return order != 0 ? order : totalTokens(b).compareTo(totalTokens(a));
      });
    }
    if (sorted.isEmpty) return const SizedBox();
    final k = cssPx(context);
    return UsageSection(
      title: cost ? '花费最多的会话' : '用量最多的会话',
      icon: TapIcon.messageSquareText,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8 * k,
          children: [
            for (final session in _open ? sorted : sorted.take(_sessionLimit))
              Builder(
                builder: (context) {
                  final rowKey = '${session.agent}:${session.sessionId}';
                  final isOpen = _expanded.contains(rowKey);
                  final matched = _matchSession(session);
                  final title = (session.title ?? '').isNotEmpty
                      ? session.title!
                      : '未命名会话 ${session.sessionId.substring(0, math.min(8, session.sessionId.length))}';
                  final parts = tokenParts(session);
                  final total = totalTokens(session);
                  void toggle() => setState(() => isOpen ? _expanded.remove(rowKey) : _expanded.add(rowKey));
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      FocusTap(
                        onTap: toggle,
                        radius: TapSizes.radiusSm * k,
                        unit: k,
                        child: Semantics(
                          container: true,
                          button: true,
                          expanded: isOpen,
                          label: '$title，点击查看 Token 明细',
                          onTap: toggle,
                          child: MouseRegion(
                            cursor: SystemMouseCursors.click,
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: toggle,
                              child: Padding(
                                padding: EdgeInsets.symmetric(vertical: 2 * k),
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.center,
                                  spacing: 6 * k,
                                  children: [
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.stretch,
                                        children: [
                                          UsageLine(
                                            name: title,
                                            value: cost ? formatUsd(_costOf(session)) : formatTokens(total),
                                          ),
                                          UsageFoot(
                                            [
                                              splitPath(session.cwd).name.isNotEmpty
                                                  ? splitPath(session.cwd).name
                                                  : '未知目录',
                                              agentNameOf(session.agent),
                                              _ago(session.updatedAt, widget.now),
                                              cost
                                                  ? '${formatTokens(total)} tokens'
                                                  : session.costUsd != null
                                                  ? '约 ${formatUsd(session.costUsd!)}'
                                                  : '',
                                            ].where((part) => part.isNotEmpty).join(' · '),
                                          ),
                                        ],
                                      ),
                                    ),
                                    AnimatedRotation(
                                      turns: isOpen ? 0.5 : 0,
                                      duration: TapMotion.fast,
                                      child: TapIconView(TapIcon.chevronDown, size: 13 * k, color: c.mutedFg),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      if (isOpen)
                        Container(
                          margin: EdgeInsets.only(top: 6 * k),
                          padding: EdgeInsets.all(10 * k),
                          decoration: BoxDecoration(
                            color: c.muted.withValues(alpha: 0.45),
                            borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                            border: Border.all(color: c.border, width: k),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            spacing: 8 * k,
                            children: [
                              SegmentedBar(
                                height: 6,
                                segments: [
                                  for (final part in parts)
                                    BarSegment(
                                      key: part.key,
                                      value: part.value.toDouble(),
                                      color: metricPartColor(context, part.key),
                                    ),
                                ],
                              ),
                              LegendGrid(
                                items: [
                                  for (final part in parts)
                                    LegendItem(
                                      key: part.key,
                                      label: part.label,
                                      value: formatTokens(part.value),
                                      share: formatShare(part.share),
                                      color: metricPartColor(context, part.key),
                                    ),
                                ],
                              ),
                              if (session.cwd.isNotEmpty || (matched != null && widget.onOpenSession != null))
                                Row(
                                  spacing: 8 * k,
                                  children: [
                                    if (session.cwd.isNotEmpty)
                                      Expanded(
                                        child: Text(
                                          session.cwd,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TapText.mono(10.2143, height: 15.0, color: c.mutedFg),
                                        ),
                                      )
                                    else
                                      const Spacer(),
                                    if (matched != null && widget.onOpenSession != null)
                                      TouchHitPad(
                                        minWidth: 36,
                                        minHeight: 36,
                                        child: TapButton(
                                          label: '打开会话',
                                          icon: TapIcon.arrowUpRight,
                                          iconSize: 12 * k,
                                          small: true,
                                          onPressed: () => widget.onOpenSession!(matched.id),
                                        ),
                                      ),
                                  ],
                                ),
                            ],
                          ),
                        ),
                    ],
                  );
                },
              ),
          ],
        ),
        if (sorted.length > _sessionLimit)
          UsageMore(total: sorted.length, open: _open, onToggle: () => setState(() => _open = !_open)),
      ],
    );
  }
}

/// 共用的「模型价格」管理區塊（用於「用量统计」頁底部與「设置 → 执行机器」）：
/// 展示當前計費價格表來源、手動同步公開價格表、每日自動更新開關、價格來源選擇與恢復內置價格表；
/// 在用量頁變更價格表後同步觸發用量與花費重新計算。
class UsageModelPrices extends StatefulWidget {
  const UsageModelPrices({
    super.key,
    required this.api,
    required this.status,
    this.readError,
    this.now,
    required this.onChanged,
    this.onConfigChanged,
    this.settingsStyle = false,
  });

  final Api api;
  final PriceStatus? status;
  final String? readError;
  final int? now;

  /// 同步或恢復內置價格表成功後呼叫（生效價格表改變，用量頁需同步重算花費）。
  final ValueChanged<Map<String, dynamic>> onChanged;

  /// 僅修改自動更新開關或價格來源（`PATCH /prices`）成功後呼叫；未提供時回落至 [onChanged]。
  final ValueChanged<Map<String, dynamic>>? onConfigChanged;

  /// 為 true 時採用設定頁 `SettingsSection` 與 `SettingRow` 樣式（用於「设置 → 执行机器」）。
  final bool settingsStyle;

  @override
  State<UsageModelPrices> createState() => _UsageModelPricesState();
}

class _UsageModelPricesState extends State<UsageModelPrices> {
  static const _sourceOptions = <(String, String)>[('models.dev', 'models.dev'), ('litellm', 'LiteLLM')];

  String? _busy;
  String? _message;
  var _epoch = 0;

  @override
  void didUpdateWidget(covariant UsageModelPrices oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.api != widget.api) {
      _epoch += 1;
      _busy = null;
      _message = null;
    }
  }

  Future<void> _runAction(String kind) async {
    if (_busy != null) return;
    if (kind == 'sync' && widget.status == null) return;
    final epoch = _epoch;
    setState(() {
      _busy = kind;
      _message = null;
    });
    try {
      final json = kind == 'sync'
          ? await widget.api.post<Map<String, dynamic>>('/prices/sync', const {})
          : await widget.api.delete<Map<String, dynamic>>('/prices');
      if (mounted && epoch == _epoch) widget.onChanged(json);
    } catch (error) {
      final detail = error is ApiError ? error.message : '$error';
      if (mounted && epoch == _epoch) {
        setState(() => _message = '${kind == 'sync' ? '同步失败' : '恢复失败'}：$detail');
      }
    } finally {
      if (mounted && epoch == _epoch) setState(() => _busy = null);
    }
  }

  Future<void> _patchConfig(String kind, Map<String, dynamic> body) async {
    if (_busy != null || widget.status == null) return;
    final epoch = _epoch;
    setState(() {
      _busy = kind;
      _message = null;
    });
    try {
      final json = await widget.api.patch<Map<String, dynamic>>('/prices', body);
      if (mounted && epoch == _epoch) (widget.onConfigChanged ?? widget.onChanged)(json);
    } catch (error) {
      final detail = error is ApiError ? error.message : '$error';
      if (mounted && epoch == _epoch) {
        setState(() => _message = '设置保存失败：$detail');
      }
    } finally {
      if (mounted && epoch == _epoch) setState(() => _busy = null);
    }
  }

  void _toggleAutoSync(bool next) => unawaited(_patchConfig('autoSync', {'autoSync': next}));

  void _setPreferredSource(String value) {
    final status = widget.status;
    if (status == null || status.customUrl || status.preferredSource == value) return;
    unawaited(_patchConfig('preferredSource', {'preferredSource': value}));
  }

  Widget _sourceRow({
    required BuildContext context,
    required PriceStatus status,
    required bool inSettings,
    required TextStyle titleStyle,
    required TextStyle noteStyle,
  }) {
    final k = cssPx(context);
    final disabled = _busy != null || status.customUrl;
    final sourceLabel = normalizePriceSource(status.source);
    final note = status.customUrl
        ? '已由环境变量固定为 ${sourceLabel.isNotEmpty ? sourceLabel : '自定义地址'}'
        : '优先从所选公开来源同步，失败时自动尝试另一来源';
    final seg = Opacity(
      opacity: disabled ? 0.5 : 1,
      child: SettingsSeg<String>(
        label: '价格来源',
        value: status.preferredSource,
        options: _sourceOptions,
        onChanged: disabled ? null : _setPreferredSource,
      ),
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 420 * k;
        final content = compact
            ? Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 6 * k,
                children: [
                  Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 12 * k,
                    runSpacing: 6 * k,
                    children: [
                      Text('价格来源', style: titleStyle),
                      seg,
                    ],
                  ),
                  Text(note, style: noteStyle),
                ],
              )
            : Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                spacing: (inSettings ? 16 : 10) * k,
                children: [
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 2 * k,
                      children: [
                        Text('价格来源', style: titleStyle),
                        Text(note, style: noteStyle),
                      ],
                    ),
                  ),
                  seg,
                ],
              );
        if (!inSettings) return content;
        return Container(
          constraints: const BoxConstraints(minHeight: 48 * 13 / 14),
          padding: EdgeInsets.symmetric(vertical: 8 * k, horizontal: setX * k),
          alignment: Alignment.centerLeft,
          child: content,
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final status = widget.status;
    final now = widget.now ?? clock.now().millisecondsSinceEpoch;
    final nextSource = normalizePriceSource(status?.source);
    final line =
        _message ??
        (_busy == 'sync'
            ? '正在从 ${nextSource.isNotEmpty ? nextSource : '网络'} 获取价格…'
            : widget.readError != null
            ? '读取失败：${widget.readError}'
            : pricesLine(status, now).isNotEmpty
            ? pricesLine(status, now)
            : '正在读取…');
    final isError = _message != null || widget.readError != null;
    final resetNote = status != null && status.supportsAutoSync
        ? '改用内置价格表（${status.builtinDate} 核对），并关闭每日自动更新'
        : '改用内置价格表（${status?.builtinDate ?? ''} 核对）';

    if (widget.settingsStyle) {
      final titleStyle = TapText.sans(13, height: 19.5, color: c.fg);
      final noteStyle = TapText.sans(11.1429, height: 17.2714, color: c.mutedFg);
      return SettingsSection(
        title: '模型价格',
        children: [
          SettingRow(
            title: '当前价格表',
            note: line,
            noteColor: isError ? c.destructive : null,
            trailing: TapButton(
              label: '同步',
              small: true,
              onPressed: _busy != null || status == null ? null : () => _runAction('sync'),
            ),
          ),
          if (status != null && status.supportsAutoSync)
            SettingSwitch(
              title: '每日自动更新',
              note: '每 24 小时自动获取最新模型标价；获取失败时保留现有价格表',
              value: status.autoSync,
              onChanged: _busy != null ? null : _toggleAutoSync,
            ),
          if (status != null && status.supportsPreferredSource)
            _sourceRow(
              context: context,
              status: status,
              inSettings: true,
              titleStyle: titleStyle,
              noteStyle: noteStyle,
            ),
          if (status?.synced ?? false)
            SettingRow(
              title: '恢复内置价格',
              note: resetNote,
              trailing: TapButton(
                label: '恢复',
                small: true,
                onPressed: _busy != null ? null : () => _runAction('reset'),
              ),
            ),
        ],
      );
    }

    final titleStyle = TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w500, color: c.fg);
    final mutedNoteStyle = TapText.sans(10.6786, height: 16.0179, color: c.mutedFg);
    final lineStyle = TapText.sans(10.6786, height: 16.0179, color: isError ? c.destructive : c.mutedFg);
    return UsageSection(
      title: '模型价格',
      icon: TapIcon.tag,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          spacing: 10 * k,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 2 * k,
                children: [
                  Text('当前价格表', style: titleStyle),
                  Text(line, style: lineStyle),
                ],
              ),
            ),
            TapButton(
              label: '同步',
              small: true,
              onPressed: _busy != null || status == null ? null : () => _runAction('sync'),
            ),
          ],
        ),
        if (status != null && status.supportsAutoSync) ...[
          Container(height: k, color: c.border),
          FocusTap(
            onTap: _busy != null ? null : () => _toggleAutoSync(!status.autoSync),
            radius: TapSizes.radiusSm * k,
            child: Semantics(
              container: true,
              label: '每日自动更新',
              hint: '每 24 小时自动获取最新模型标价；获取失败时保留现有价格表',
              toggled: status.autoSync,
              enabled: _busy == null,
              excludeSemantics: true,
              onTap: _busy != null ? null : () => _toggleAutoSync(!status.autoSync),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: _busy != null ? null : () => _toggleAutoSync(!status.autoSync),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  spacing: 10 * k,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: 2 * k,
                        children: [
                          Text('每日自动更新', style: titleStyle),
                          Text('每 24 小时自动获取最新模型标价；获取失败时保留现有价格表', style: mutedNoteStyle),
                        ],
                      ),
                    ),
                    TapSwitch(on: status.autoSync, enabled: _busy == null),
                  ],
                ),
              ),
            ),
          ),
        ],
        if (status != null && status.supportsPreferredSource) ...[
          Container(height: k, color: c.border),
          _sourceRow(
            context: context,
            status: status,
            inSettings: false,
            titleStyle: titleStyle,
            noteStyle: mutedNoteStyle,
          ),
        ],
        if (status?.synced ?? false) ...[
          Container(height: k, color: c.border),
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            spacing: 10 * k,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 2 * k,
                  children: [
                    Text('恢复内置价格', style: titleStyle),
                    Text(resetNote, style: mutedNoteStyle),
                  ],
                ),
              ),
              TapButton(label: '恢复', small: true, onPressed: _busy != null ? null : () => _runAction('reset')),
            ],
          ),
        ],
      ],
    );
  }
}
