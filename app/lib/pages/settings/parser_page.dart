// 設定的「对话解析」（web/src/ParserSection.tsx、web/src/ParserPage.tsx）：各 CLI 讀取紀錄的外掛。一個 CLI 一列（外掛
// 版本與最近一次體檢的結果），點進去是該 CLI 的一頁：版本、支援的內容、紀錄、體檢（未識別的展開，已讀取、已略過的
// 收著；有樣本的種類點了展開已去除內容的樣本；最後一列複製固定格式的「问题报告」，見 logic/parser_report.dart）、維護（核對
// 當前版本、清除解析快取）與更新記錄。屬於最上面選的那台伺服器。數字照網頁端量的（app/tool/spec/measure.mjs 的 settings 加
// `PARSER=1 SECTION=对话解析 CLICK=Claude Code`）。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../logic/agent_kinds.dart' show hasTranscript;
import '../../logic/backend_info.dart';
import '../../logic/format.dart' show relativeTime;
import '../../logic/machine.dart' show memoryText;
import '../../logic/parser_report.dart' show parserProblems, parserReport, sampleText;
import '../../logic/settings_nav.dart' show ParserBrief, agentLabel;
import '../../state/notice_feeds.dart' show parserFeedOf;
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import 'parts.dart';
import 'settings.dart';

/// 支援的內容的名稱（parserApi.ts 的 ABILITY_LABEL，鍵對應後端的 harness::ABILITIES）。
const abilityLabels = {
  'conversation': '对话',
  'thinking': '思考',
  'subagents': '子代理',
  'state': '忙闲状态',
  'paused': '等待子代理',
  'backgrounds': '后台命令',
  'usage': '用量与费用',
  'limits': '额度',
  'images': '图片',
  'history': '历史对话',
  'titles': '对话名称',
  'rewinds': '回退',
};

/// 數量與單位：一萬以上寫作「1.7 万行」，以下寫作「980 行」。
String countText(num count, String unit) {
  if (count >= 10000) {
    final value = (count / 10000 * 10).round() / 10;
    return '${value == value.roundToDouble() ? value.toInt() : value} 万$unit';
  }
  return '$count $unit';
}

/// 版本範圍：「2.1.308–2.1.310」；只有一個版本時寫該版本，沒有時是空字串。
String versionRange(List<String> versions) {
  if (versions.isEmpty) return '';
  return versions.first == versions.last ? versions.first : '${versions.first}–${versions.last}';
}

/// 「对话解析」清單的一列：「v2 · 2 种未识别」「v2 · 全部可识别」「v2 · 尚未体检」。
String briefText(ParserBrief brief) {
  if (brief.at == null) return 'v${brief.version} · 尚未体检';
  return 'v${brief.version} · ${brief.unknown.isNotEmpty ? '${brief.unknown.length} 种未识别' : '全部可识别'}';
}

/// 體檢的一行摘要：份數、行數、大小，過大、較舊、無法解析的另外寫。
String censusText(Map<String, dynamic> census) => [
  '${census['files'] ?? 0} 份',
  countText((census['lines'] as num?) ?? 0, '行'),
  memoryText(((census['bytes'] as num?) ?? 0).toDouble()),
  if (((census['partial'] as num?) ?? 0) > 0) '${census['partial']} 份过大，仅读取末尾 16 MB',
  if (((census['left'] as num?) ?? 0) > 0) '${census['left']} 份较旧，未扫描',
  if (((census['broken'] as num?) ?? 0) > 0) '${census['broken']} 行无法解析',
].join(' · ');

/// 讀 `/parsers`（各 CLI 的摘要）：清單與第一層的摘要共用。
Future<List<ParserBrief>> loadBriefs(Api api) async {
  final list = await api.get<List<dynamic>>('/parsers');
  return [
    for (final item in list)
      if (item is Map)
        (
          agent: item['agent'] as String? ?? '',
          version: (item['version'] as num?)?.toInt() ?? 0,
          at: (item['at'] as num?)?.toInt(),
          unknown: [
            for (final kind in item['unknown'] as List? ?? const [])
              if (kind is Map) kind['name'] as String? ?? '',
          ],
        ),
  ];
}

/// 目錄式的一列（AgentPages.tsx 的 Entry）：左邊名稱（14×縮放），右邊灰色的值（最多兩行，提醒色時是琥珀），能點的
/// 末尾一個箭頭。
class EntryRow extends StatelessWidget {
  const EntryRow({
    super.key,
    required this.label,
    required this.value,
    this.onTap,
    this.mono = false,
    this.warn = false,
  });

  final String label;
  final String value;
  final VoidCallback? onTap;
  final bool mono;
  final bool warn;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final color = warn ? c.warning : c.mutedFg;
    final row = Container(
      constraints: const BoxConstraints(minHeight: 48 * 13 / 14),
      padding: EdgeInsets.symmetric(vertical: 8 * k, horizontal: setX * k),
      child: Row(
        spacing: 12 * k,
        children: [
          Text(label, style: TapText.sans(13, height: 19.5, color: c.fg)),
          Expanded(
            child: Text(
              value,
              textAlign: TextAlign.right,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: mono
                  ? TapText.mono(11.1429, height: 16.1571, color: color)
                  : TapText.sans(12.0714, height: 17.5036, color: color),
            ),
          ),
          if (onTap != null)
            Transform.translate(
              offset: Offset(6 * k, 0),
              child: Opacity(opacity: 0.7, child: TapIconView(TapIcon.chevronRight, size: 16, color: c.mutedFg)),
            ),
        ],
      ),
    );
    if (onTap == null) return Semantics(container: true, label: '$label，$value', excludeSemantics: true, child: row);
    // 鍵盤（`button.setting-row`）：外框畫在裡面（離 −2）。
    return FocusTap(
      onTap: onTap,
      unit: cssPx(context),
      ring: RingStyle.inside,
      child: Semantics(
        container: true,
        button: true,
        label: '$label，$value',
        excludeSemantics: true,
        onTap: onTap,
        child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: onTap, child: row),
      ),
    );
  }
}

class ParserSection extends StatefulWidget {
  const ParserSection({super.key, this.initial});

  /// 一打開就是這個 CLI 的一頁（會話欄底部「有未识别的记录」那一行；網頁端 Settings 的 parser）。
  final String? initial;

  @override
  State<ParserSection> createState() => _ParserSectionState();
}

class _ParserSectionState extends State<ParserSection> {
  late final SettingsController _controller = SettingsScope.read(context);
  List<ParserBrief>? _briefs;

  @override
  void initState() {
    super.initState();
    _load();
    final initial = widget.initial;
    if (initial != null) {
      // 等這一格畫完才推入：記下現在的導航代數與伺服器，等的時候換過分類或伺服器就不推。
      final epoch = navEpochOf(context);
      final viewed = _controller.viewed;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _controller.viewed != viewed) return;
        final agent = _controller.scopedInfo?.agents.where((agent) => agent.id == initial).firstOrNull;
        if (agent != null) _open(context, agent, epoch: epoch);
      });
    }
  }

  void _open(BuildContext context, AgentInfo agent, {int? epoch}) => openLevel(
    context,
    title: agentLabel(agent.id, agent.name),
    back: '对话解析',
    epoch: epoch,
    // 手機上推入的一頁要自己捲動（Agent 那邊打開同一頁時包了，見 agent_detail.dart 的 _level）；電腦上右邊那一欄已經會捲。
    // 若未包捲動容器，內容超出畫面高度時下方整段會溢出且無法捲動。
    builder: (inner) {
      final page = ParserPage(agent: agent, onChanged: _load);
      return SplitLevels.of(inner) == null ? SettingsScroll(child: page) : page;
    },
  );

  Future<void> _load() async {
    // 會話欄底部的提示照本機的摘要：看本機時（體檢、核對之後）跟著重讀（網頁端 invalidateQueries(['parsers'])）。
    if (_controller.viewed == null) unawaited(parserFeedOf(_controller.localApi).refresh());
    try {
      final briefs = await loadBriefs(_controller.scopedApi);
      if (!mounted) return;
      setState(() => _briefs = briefs);
      _controller.note(() => _controller.parserBriefs = briefs);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.of(context);
    final info = controller.scopedInfo!;
    final agents = info.agents.where((agent) => hasTranscript(agent.id)).toList();
    return SettingsSection(
      children: [
        for (final agent in agents)
          () {
            final brief = _briefs?.where((item) => item.agent == agent.id).firstOrNull;
            return EntryRow(
              label: agentLabel(agent.id, agent.name),
              value: brief != null ? briefText(brief) : '',
              warn: brief != null && brief.unknown.isNotEmpty,
              onTap: () => _open(context, agent),
            );
          }(),
      ],
    );
  }
}

/// 一個 CLI 的對話解析頁（ParserPage.tsx）。
class ParserPage extends StatefulWidget {
  const ParserPage({super.key, required this.agent, this.onChanged});

  final AgentInfo agent;

  /// 體檢、核對之後，清單與第一層的摘要跟著重新讀取。
  final VoidCallback? onChanged;

  @override
  State<ParserPage> createState() => _ParserPageState();
}

class _ParserPageState extends State<ParserPage> {
  late final SettingsController _controller = SettingsScope.read(context);
  late final Api _api = _controller.scopedApi;
  Map<String, dynamic>? _info;
  Map<String, dynamic>? _status;
  String? _error;
  String? _busy;
  final _errors = <String, String>{};
  String? _verified;
  String? _cleared;
  var _confirmReset = false;

  /// 複製問題報告之後按鈕寫 2 秒「已复制」或「复制失败」。
  String? _copied;
  Timer? _copiedTimer;

  String get _path => '/agents/${Uri.encodeComponent(widget.agent.id)}';

  @override
  void dispose() {
    _copiedTimer?.cancel();
    super.dispose();
  }

  /// 複製固定格式的問題報告（logic/parser_report.dart）：已安裝的版本與它是否比已核對的新照版本卡（`/status`），執行機器照那台
  /// 的 `/info`。
  Future<void> _copyReport(Map<String, dynamic> info, String? installed, bool newer) async {
    final server = _controller.scopedInfo;
    final report = parserReport(
      agent: widget.agent.id,
      info: info,
      installed: installed,
      newer: newer,
      server: (version: server?.version, os: server?.os, arch: server?.arch),
      now: clock.now().millisecondsSinceEpoch,
    );
    var done = '已复制';
    try {
      await Clipboard.setData(ClipboardData(text: report));
    } on Object {
      done = '复制失败';
    }
    if (!mounted) return;
    setState(() => _copied = done);
    _copiedTimer?.cancel();
    _copiedTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = null);
    });
  }

  @override
  void initState() {
    super.initState();
    _api
        .get<Map<String, dynamic>>('$_path/parser')
        .then(
          (info) {
            if (mounted) setState(() => _info = info);
          },
          onError: (error) {
            if (mounted) setState(() => _error = '$error');
          },
        );
    _api.get<Map<String, dynamic>>('$_path/status').then((status) {
      if (mounted) setState(() => _status = status);
    }, onError: (_) {});
  }

  Future<void> _run(String kind, Future<void> Function() action) async {
    setState(() {
      _busy = kind;
      _errors.remove(kind);
    });
    try {
      await action();
      widget.onChanged?.call();
    } catch (error) {
      if (mounted) setState(() => _errors[kind] = '$error');
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  Widget _note(String text, {required Color color, TapIcon? icon}) {
    final k = cssPx(context);
    return Padding(
      padding: EdgeInsets.symmetric(vertical: 8 * k, horizontal: setX * k),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 6 * k,
        children: [
          if (icon != null)
            Padding(
              padding: EdgeInsets.only(top: 2 * k),
              child: TapIconView(icon, size: 14, color: color),
            ),
          Expanded(
            child: Text(text, style: TapText.sans(11.6071, height: 17.4107, color: color)),
          ),
        ],
      ),
    );
  }

  Widget _action({required String title, required String note, required Widget button}) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      constraints: const BoxConstraints(minHeight: 48 * 13 / 14),
      padding: EdgeInsets.symmetric(vertical: 8 * k, horizontal: setX * k),
      child: Row(
        spacing: 12 * k,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 2 * k,
              children: [
                Text(title, style: TapText.sans(13, height: 19.5, color: c.fg)),
                Text(note, style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg)),
              ],
            ),
          ),
          button,
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final body = _body(context);
    if (SplitLevels.of(context) == null) return body;
    // 電腦上自己寫標題（ParserSection.tsx 的 `.agent-subtitle`：16×縮放、600，下面隔 12；手機寫在標題列）。
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB((setX + 1) * k, 0, (setX + 1) * k, 12 * k),
          child: Semantics(
            header: true,
            child: Text(
              agentLabel(widget.agent.id, widget.agent.name),
              style: TapText.sans(14.8571, height: 22.2857, weight: FontWeight.w600, color: c.fg),
            ),
          ),
        ),
        body,
      ],
    );
  }

  Widget _body(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final data = _info;
    if (data == null) {
      return _error != null
          ? _note(_error!, color: c.destructive, icon: TapIcon.circleX)
          : Row(
              spacing: 8 * k,
              children: [
                Spinner(size: 14, color: c.mutedFg),
                Text('正在读取…', style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg)),
              ],
            );
    }
    final now = clock.now().millisecondsSinceEpoch;
    final census = data['census'] is Map ? (data['census'] as Map).cast<String, dynamic>() : null;
    final verified = data['verified'] is Map ? data['verified'] as Map : null;
    final checked = data['checked'] as String? ?? '';
    final installed = _status?['version'] as String?;
    final parser = _status?['parser'] is Map ? _status!['parser'] as Map : null;
    final newer = parser?['newer'] == true;
    final records = data['records'] is Map ? (data['records'] as Map) : const {};
    final kinds = [
      for (final kind in census?['kinds'] as List? ?? const [])
        if (kind is Map) kind.cast<String, dynamic>(),
    ];
    final unknown = kinds.where((kind) => kind['state'] == 'unknown').length;
    final changes = [
      for (final change in data['changes'] as List? ?? const [])
        if (change is Map) change,
    ];
    final name = agentLabel(widget.agent.id, widget.agent.name);
    return SettingsSections(
      // 整頁是 `.doc-page parser-page`：段與段之間是 flex 的 gap 12 加 `.settings-section + .settings-section` 的 22。
      gap: SettingsSections.docPageGap,
      children: [
        SettingsSection(
          title: '版本',
          children: [
            EntryRow(label: '外挂版本', value: 'v${data['version']}'),
            EntryRow(
              label: '已核对版本',
              value: verified != null && verified['version'] == checked ? '$checked（本机核对）' : '$checked（内置）',
            ),
            if (installed != null)
              EntryRow(label: '已安装版本', value: newer ? '$installed（高于已核对版本）' : installed, warn: newer),
            EntryRow(label: '源码位置', value: '${data['source']}/', mono: true),
          ],
        ),
        SettingsSection(
          title: '支持的内容',
          children: [
            Padding(
              padding: EdgeInsets.symmetric(vertical: 12 * k, horizontal: setX * k),
              child: Wrap(
                spacing: 6 * k,
                runSpacing: 6 * k,
                children: [
                  for (final ability in data['abilities'] as List? ?? const [])
                    if (ability is Map)
                      _Ability(
                        label: abilityLabels[ability['key']] ?? '${ability['key']}',
                        has: ability['has'] == true,
                      ),
                ],
              ),
            ),
          ],
        ),
        SettingsSection(
          title: '记录',
          children: [
            for (final root in records['roots'] as List? ?? const []) EntryRow(label: '位置', value: '$root', mono: true),
            EntryRow(
              label: '数量',
              value: '${records['files'] ?? 0} 份 · ${memoryText(((records['bytes'] as num?) ?? 0).toDouble())}',
            ),
            if (records['newest'] case final num newest when newest > 0)
              EntryRow(label: '最近更新', value: relativeTime(newest.toInt(), now)),
            for (final version in census?['versions'] as List? ?? const [])
              if (version is Map)
                EntryRow(
                  label: '${version['version']}',
                  value: '${version['files']} 份 · ${countText((version['lines'] as num?) ?? 0, '行')}',
                ),
          ],
        ),
        SettingsSection(
          title: '体检',
          children: [
            Container(
              constraints: const BoxConstraints(minHeight: 48 * 13 / 14),
              padding: EdgeInsets.symmetric(vertical: 8 * k, horizontal: setX * k),
              child: Row(
                spacing: 12 * k,
                children: [
                  Expanded(
                    child: Text(
                      census != null
                          ? '${relativeTime((census['at'] as num? ?? 0).toInt(), now)} · ${censusText(census)}'
                          : '尚未体检',
                      style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg),
                    ),
                  ),
                  TapButton(
                    label: census != null ? '重新体检' : '体检',
                    icon: TapIcon.stethoscope,
                    iconSize: 14 * k,
                    gap: 6 * k,
                    small: true,
                    primary: census == null,
                    spin: _busy == 'check',
                    onPressed: _busy == 'check'
                        ? null
                        : () => _run('check', () async {
                            final next = await _api.post<Map<String, dynamic>>('$_path/parser/check', const {});
                            if (mounted) setState(() => _info = {...data, 'census': next});
                          }),
                  ),
                ],
              ),
            ),
            if (_errors['check'] case final error?) _note(error, color: c.destructive, icon: TapIcon.circleX),
            // 體檢的結果（`.parser-groups`：上 4、下 8，整塊是卡片裡的一列）：沒見過的攤開，讀的、略過的收著。
            if (census != null)
              Padding(
                padding: EdgeInsets.only(top: 4 * k, bottom: 8 * k),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (unknown == 0) _note('全部可识别', color: c.success, icon: TapIcon.circleCheck),
                    for (final (state, title) in const [('unknown', '未识别'), ('read', '已读取'), ('skipped', '已略过')])
                      if (kinds.any((kind) => kind['state'] == state))
                        _KindGroup(
                          title: '$title ${kinds.where((kind) => kind['state'] == state).length}',
                          warn: state == 'unknown',
                          kinds: [
                            for (final kind in kinds)
                              if (kind['state'] == state) kind,
                          ],
                        ),
                  ],
                ),
              ),
            // 問題報告（parserReport.ts）：固定格式的 Markdown，複製後交給開發者；按鈕寫 2 秒「已复制」或「复制失败」。
            if (census != null)
              _action(
                title: '问题报告',
                note: switch (parserProblems(data, installed, newer).length) {
                  0 => '未发现问题',
                  final count => '$count 个问题，可提交给开发者',
                },
                button: TapButton(
                  label: _copied ?? '复制',
                  icon: _copied == '已复制' ? TapIcon.check : TapIcon.copy,
                  iconSize: 14 * k,
                  iconStroke: _copied == '已复制' ? 2 : 1.75,
                  gap: 6 * k,
                  small: true,
                  onPressed: () => unawaited(_copyReport(data, installed, newer)),
                ),
              ),
          ],
        ),
        SettingsSection(
          title: '维护',
          children: [
            _action(
              title: '核对当前版本',
              note: newer && installed != null ? '将 $installed 标记为已核对' : '已核对至 $checked',
              button: TapButton(
                label: '核对',
                small: true,
                spin: _busy == 'verify',
                onPressed: !newer || _busy == 'verify'
                    ? null
                    : () => _run('verify', () async {
                        final next = await _api.post<Map<String, dynamic>>('$_path/parser/verify', const {});
                        if (mounted) {
                          setState(() {
                            _info = next;
                            _verified = next['checked'] as String?;
                          });
                        }
                      }),
              ),
            ),
            if (_errors['verify'] case final error?) _note(error, color: c.destructive, icon: TapIcon.circleX),
            if (_verified != null) _note('核对完成：$_verified', color: c.success, icon: TapIcon.circleCheck),
            _action(
              title: '清除解析缓存',
              note: '按当前外挂重新读取对话与用量',
              button: _confirmReset
                  ? const SizedBox.shrink()
                  : TapButton(
                      label: '清除',
                      small: true,
                      onPressed: _busy == 'reset'
                          ? null
                          : () => setState(() {
                              _confirmReset = true;
                              _cleared = null;
                            }),
                    ),
            ),
            if (_confirmReset)
              Padding(
                padding: EdgeInsets.fromLTRB(setX * k, 0, setX * k, 8 * k),
                child: Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 8 * k,
                  runSpacing: 8 * k,
                  children: [
                    Text('清除 $name 的解析缓存？长对话首次打开会较慢。', style: TapText.sans(11.6071, height: 17.4107, color: c.fg2)),
                    TapButton(label: '取消', small: true, onPressed: () => setState(() => _confirmReset = false)),
                    TapButton(
                      label: '清除',
                      small: true,
                      danger: true,
                      onPressed: () {
                        setState(() => _confirmReset = false);
                        _run('reset', () async {
                          final result = await _api.post<Map<String, dynamic>>('$_path/parser/reset', const {});
                          if (mounted) {
                            setState(() => _cleared = '已清除：回退索引 ${result['index']} 份，用量缓存 ${result['usage']} 份');
                          }
                        });
                      },
                    ),
                  ],
                ),
              ),
            if (_busy == 'reset') _note('正在清除…', color: c.fg),
            if (_cleared != null) _note(_cleared!, color: c.success, icon: TapIcon.circleCheck),
            if (_errors['reset'] case final error?) _note(error, color: c.destructive, icon: TapIcon.circleX),
          ],
        ),
        if (changes.isNotEmpty)
          SettingsSection(
            title: '更新记录',
            children: [
              // 整份是卡片裡的一列（`ol.parser-changes`）：版與版之間沒有線；一版一列，上下 10、左右 14，版本是等寬字。
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final change in changes)
                    Padding(
                      padding: EdgeInsets.symmetric(vertical: 10 * k, horizontal: setX * k),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: 10 * k,
                        children: [
                          Text(
                            'v${change['version']}',
                            style: TapText.mono(12.0714, height: 18.1071, weight: FontWeight.w500, color: c.fg),
                          ),
                          Expanded(
                            child: Text(
                              '${change['text']}',
                              style: TapText.sans(12.0714, height: 18.1071, color: c.fg),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ],
          ),
      ],
    );
  }
}

/// 支援的內容的一個標籤（`.parser-abilities li`）：膠囊，支援的打勾，不支援的虛線框淡掉。
class _Ability extends StatelessWidget {
  const _Ability({required this.label, required this.has});

  final String label;
  final bool has;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Semantics(
      label: has ? label : '$label：不支持',
      excludeSemantics: true,
      child: Container(
        padding: EdgeInsets.fromLTRB(7 * k, 3 * k, 9 * k, 3 * k),
        decoration: BoxDecoration(
          border: Border.all(color: c.border, width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusPill),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 4 * k,
          children: [
            TapIconView(has ? TapIcon.check : TapIcon.minus, size: 13, stroke: 2, color: has ? c.success : c.mutedFg),
            Text(label, style: TapText.sans(11.6071, height: 17.4107, color: has ? c.fg : c.mutedFg)),
          ],
        ),
      ),
    );
  }
}

/// 體檢的一組（`.parser-group`）：未識別的攤開、不能收起（提醒色的圖示與字，`h4`），已讀取、已略過的收著（`details`，前面一個
/// 箭頭，展開時轉向下方）。標題 11.6071／17.4107、500，上 8、左右 14、下 4；種類一列一個（[_KindRow]）。
class _KindGroup extends StatefulWidget {
  const _KindGroup({required this.title, required this.warn, required this.kinds});

  final String title;

  /// 未識別的那一組。
  final bool warn;
  final List<Map<String, dynamic>> kinds;

  @override
  State<_KindGroup> createState() => _KindGroupState();
}

class _KindGroupState extends State<_KindGroup> {
  late var _open = widget.warn;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final color = widget.warn ? c.warning : c.fg2;
    final head = Padding(
      padding: EdgeInsets.fromLTRB(setX * k, 8 * k, setX * k, 4 * k),
      child: Row(
        spacing: 6 * k,
        children: [
          if (widget.warn) TapIconView(TapIcon.circleAlert, size: 14, color: color) else _Chevron(open: _open),
          Flexible(
            child: Text(
              widget.title,
              style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: color),
            ),
          ),
        ],
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.warn)
          Semantics(header: true, child: head)
        else
          FocusTap(
            onTap: () => setState(() => _open = !_open),
            unit: cssPx(context),
            child: Semantics(
              container: true,
              button: true,
              expanded: _open,
              label: widget.title,
              excludeSemantics: true,
              onTap: () => setState(() => _open = !_open),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => setState(() => _open = !_open),
                child: head,
              ),
            ),
          ),
        if (_open)
          for (final kind in widget.kinds) _KindRow(kind: kind, warn: widget.warn),
      ],
    );
  }
}

/// 可以展開的那一列前面的箭頭（`.parser-chevron`）：13、線寬 2、淡色，展開時轉 90 度（150 毫秒）。
class _Chevron extends StatelessWidget {
  const _Chevron({required this.open});

  final bool open;

  @override
  Widget build(BuildContext context) => AnimatedRotation(
    turns: open ? 0.25 : 0,
    duration: TapMotion.fast,
    child: TapIconView(TapIcon.chevronRight, size: 13, stroke: 2, color: TapTheme.colorsOf(context).mutedFg),
  );
}

/// 體檢的一個種類（`.parser-kind`）：上下 4、左右 14；左邊名稱（等寬 11.1429，未識別的是提醒色，放不下時省略），右邊行數與
/// 寫入它的 CLI 版本（10.6786，淡色），兩邊照基線對齊。未識別的種類有已去除內容的樣本時前面一個箭頭，點了展開樣本
/// （`.parser-sample`：上 4、左右 14、下 8，內距 8 10，淡底、圓角 8，等寬 10.6786、行高 1.5，最高 240，太長在框裡捲）。
class _KindRow extends StatefulWidget {
  const _KindRow({required this.kind, required this.warn});

  final Map<String, dynamic> kind;
  final bool warn;

  @override
  State<_KindRow> createState() => _KindRowState();
}

class _KindRowState extends State<_KindRow> {
  var _open = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final kind = widget.kind;
    final name = '${kind['name']}';
    final meta = [
      countText((kind['lines'] as num?) ?? 0, '行'),
      versionRange([for (final version in kind['versions'] as List? ?? const []) '$version']),
    ].where((part) => part.isNotEmpty).join(' · ');
    // 網頁端的 `kind.sample !== undefined`：有這個鍵就算有樣本（樣本本身可以是 null）。
    final sampled = kind.containsKey('sample');
    final row = Padding(
      padding: EdgeInsets.symmetric(vertical: 4 * k, horizontal: setX * k),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        crossAxisAlignment: CrossAxisAlignment.baseline,
        textBaseline: TextBaseline.alphabetic,
        spacing: 12 * k,
        children: [
          Flexible(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 4 * k,
              children: [
                if (sampled) _Chevron(open: _open),
                Flexible(
                  child: Text(
                    name,
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.mono(11.1429, height: 16.7143, color: widget.warn ? c.warning : c.fg),
                  ),
                ),
              ],
            ),
          ),
          Text(
            meta,
            style: TapText.sans(
              10.6786,
              height: 16.0179,
              color: c.mutedFg,
            ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
          ),
        ],
      ),
    );
    if (!sampled) return Semantics(container: true, label: '$name，$meta', excludeSemantics: true, child: row);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        FocusTap(
          onTap: () => setState(() => _open = !_open),
          unit: cssPx(context),
          child: Semantics(
            container: true,
            button: true,
            expanded: _open,
            label: '$name，$meta',
            excludeSemantics: true,
            onTap: () => setState(() => _open = !_open),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => setState(() => _open = !_open),
              child: row,
            ),
          ),
        ),
        if (_open)
          Container(
            margin: EdgeInsets.fromLTRB(setX * k, 4 * k, setX * k, 8 * k),
            constraints: BoxConstraints(maxHeight: 240 * k),
            decoration: BoxDecoration(
              color: c.codeBg,
              border: Border.all(color: c.codeBorder, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            ),
            child: SingleChildScrollView(
              padding: EdgeInsets.symmetric(vertical: 8 * k, horizontal: 10 * k),
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Text(
                  sampleText(kind['sample']),
                  softWrap: false,
                  style: TapText.mono(10.6786, height: 16.0179, color: c.codeFg),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
