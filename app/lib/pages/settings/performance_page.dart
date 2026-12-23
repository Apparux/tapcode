// 設定的「性能」（本設備：畫面幀率監看）與「实测指标」（伺服器：執行內核與推送／解析實測指標）。
// 網頁端原有的 GPU 加速、虛擬列表、串流動畫為舊網頁端特有（Flutter 預設使用 GPU 與按需繪製）；
// 伺服器的「实测指标」在開啟時讀取一次 `/metrics`，之後經事件連線每 5 秒接收更新，「收到 → 处理完」「收到 → 画完」
// 並列顯示「这台」（state/render_timing.dart）與伺服器彙總的「全部」。
import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../logic/format.dart' show relativeTime;
import '../../state/render_timing.dart';
import '../../state/workspace.dart';
import '../../ui/css_lines.dart';
import '../../ui/form.dart' show cssPx;
import '../client_memory_sheet.dart' show ClientMemoryBreakdown;
import 'parts.dart';
import 'settings.dart';

String _megabytes(num bytes) => bytes == 0
    ? '0 KB'
    : bytes >= 1024 * 1024
    ? '${(bytes / 1024 / 1024).toStringAsFixed(bytes >= 100 * 1024 * 1024 ? 0 : 1)} MB'
    : '${(bytes / 1024).round() < 1 ? 1 : (bytes / 1024).round()} KB';

/// 毫秒取整數就夠了（窄螢幕上一行放得下）。
String _number(num value) => value < 1 ? '<1' : '${value.round()}';

/// 「中位 35 · 95% 42 ms」。
String latencyText(Map<String, dynamic>? summary) {
  final count = (summary?['count'] as num?) ?? 0;
  if (summary == null || count == 0) return '还没有数据';
  return '中位 ${_number(summary['p50'] as num? ?? 0)} · 95% ${_number(summary['p95'] as num? ?? 0)} ms';
}

/// 性能（本设备）：在畫面上顯示幀率監看（存於本機 Prefs，僅影響當前設備）。
class LocalPerformancePage extends StatelessWidget {
  const LocalPerformancePage({super.key});

  @override
  Widget build(BuildContext context) {
    final prefs = SettingsScope.read(context).prefs;
    return ListenableBuilder(
      listenable: prefs,
      builder: (context, _) => SettingsSections(
        children: [
          SettingsSection(
            children: [
              SettingAnchor(
                ids: const {'perf-monitor'},
                radius: 0,
                child: SettingSwitch(
                  title: '显示性能监看',
                  note: '在画面上显示帧率。更改立即应用。',
                  value: prefs.performanceMonitor,
                  onChanged: (on) => prefs.performanceMonitor = on,
                ),
              ),
              if (prefs.performanceMonitor)
                SettingAnchor(
                  ids: const {'fps-only'},
                  radius: 0,
                  child: SettingSwitch(
                    title: '仅显示 FPS',
                    note: '右上角只显示绿色帧率数字，不影响点击。',
                    value: prefs.compactPerformanceMonitor,
                    onChanged: (on) => prefs.compactPerformanceMonitor = on,
                  ),
                ),
            ],
          ),
          const ClientMemoryBreakdown(),
        ],
      ),
    );
  }
}

/// 实测指标（服务器）：讀取所選伺服器的 `/metrics` 與事件串流推送。
class ServerMetricsPage extends StatefulWidget {
  const ServerMetricsPage({super.key});

  @override
  State<ServerMetricsPage> createState() => _ServerMetricsPageState();
}

class _ServerMetricsPageState extends State<ServerMetricsPage> {
  late final SettingsController _controller = SettingsScope.read(context);
  late final ServerSpace? _space = _controller.spaceFor(_controller.viewed);
  late final Api _api = _controller.scopedApi;
  Map<String, dynamic>? _report;
  var _failed = false;

  @override
  void initState() {
    super.initState();
    final space = _space;
    if (space != null) {
      space.listen(_message);
      space.onReady(_watch);
      _watch();
    }
    _api
        .get<Map<String, dynamic>>('/metrics')
        .then(
          (report) {
            if (mounted) setState(() => _report = report);
          },
          onError: (_) {
            if (mounted) setState(() => _failed = true);
          },
        );
  }

  @override
  void dispose() {
    final space = _space;
    if (space != null) {
      space.unlisten(_message);
      space.offReady(_watch);
      space.send({'type': 'metrics', 'on': false});
    }
    super.dispose();
  }

  void _watch() => _space?.send({'type': 'metrics', 'on': true});

  void _message(Map<String, dynamic> message) {
    if (message['type'] != 'metrics' || message['report'] is! Map) return;
    if (mounted) setState(() => _report = (message['report'] as Map).cast<String, dynamic>());
  }

  @override
  Widget build(BuildContext context) {
    final data = _report;
    final now = DateTime.now().millisecondsSinceEpoch;
    Map<String, dynamic>? part(String key) => data?[key] is Map ? (data![key] as Map).cast<String, dynamic>() : null;
    final process = [
      for (final sample in data?['process'] as List? ?? const [])
        if (sample is Map) sample.cast<String, dynamic>(),
    ];
    final latest = process.lastOrNull;
    num peak(String key) =>
        process.fold<num>(0, (top, sample) => (sample[key] as num? ?? 0) > top ? sample[key] as num : top);
    final scans = data?['scans'] as List? ?? const [];
    final scan = scans.isNotEmpty && scans.first is Map ? (scans.first as Map).cast<String, dynamic>() : null;
    final wire = part('wire');
    final parse = part('parse');
    final replay = part('replay');
    final raw = (wire?['raw'] as num?) ?? 0;
    final saved = raw > 0 ? 1 - ((wire?['sent'] as num?) ?? 0) / raw : 0;
    final parses = ((parse?['parsed'] as num?) ?? 0) + ((parse?['shared'] as num?) ?? 0);
    final since = (data?['since'] as num?)?.toInt();
    String ago(int at) {
      final text = relativeTime(at, now);
      return RegExp(r'(分钟|小时|天)$').hasMatch(text) ? '$text前' : text;
    }

    return SettingsSection(
      title: '实测指标',
      note: data != null
          ? '服务${since == null ? '' : ago(since)}启动以来的数字（延迟只看最近 10 分钟），每 5 秒更新；只留在服务器的内存里。「处理完」是新内容放进页面的时候，「画完」是浏览器画完那一帧的时候（浏览器不提供像素真正上屏的时间，之后的合成与屏幕刷新通常再晚一帧以内）。「共用」是电脑和手机同时看同一个对话时，用了另一个连接刚解析好的结果。'
          : _failed
          ? '无法读取服务器指标'
          : '正在读取…',
      children: [
        FactRow(label: '推送延迟（写入 → 送出）', value: latencyText(part('push'))),
        // 「这台」是這台裝置自己量的（state/render_timing.dart），「全部」是伺服器收到的各台裝置的（`.metric-pair`：靠右、
        // 隔 2 的兩行）。
        FactRow(
          label: '收到 → 处理完',
          child: _Pair(
            first: '这台 ${latencyText(renderSummary(RenderTiming.instance.commits))}',
            second: '全部 ${latencyText(part('render'))}',
          ),
        ),
        FactRow(
          label: '收到 → 画完',
          child: _Pair(
            first: '这台 ${latencyText(renderSummary(RenderTiming.instance.paints))}',
            second: '全部 ${latencyText(part('paint'))}',
          ),
        ),
        FactRow(label: '执行内核 CPU', value: latest != null ? '${latest['cpu']}%（10 分钟内最高 ${peak('cpu')}%）' : '还没有数据'),
        FactRow(
          label: '执行内核内存（RSS）',
          value: latest != null ? '${_megabytes(latest['rss'] as num? ?? 0)}（最高 ${_megabytes(peak('rss'))}）' : '还没有数据',
        ),
        FactRow(
          label: '终端回放占用内存',
          value: replay != null ? '${_megabytes(replay['memory'] as num? ?? 0)}（${replay['sessions'] ?? 0} 个会话）' : '—',
        ),
        FactRow(
          label: '事件连接的压缩',
          child: raw > 0
              ? _Pair(
                  first:
                      '${_megabytes(raw)} → ${_megabytes((wire?['sent'] as num?) ?? 0)}（省 ${(saved * 100).round()}%）',
                  second: '压缩用了 ${wire?['packingMs'] ?? 0} ms',
                )
              : const Text('还没有数据'),
        ),
        FactRow(label: '对话记录解析', value: parses > 0 ? '$parses 次 · 共用 ${parse?['shared'] ?? 0} 次' : '还没有数据'),
        FactRow(
          label: '长记录的回退扫描',
          value: scan != null
              ? '最近一次扫了 ${_megabytes(scan['bytes'] as num? ?? 0)}，用了 ${_number(scan['ms'] as num? ?? 0)} ms${scan['resumed'] == true ? '（接着上次存的结果）' : ''}'
              : '还没有扫过长记录',
        ),
      ],
    );
  }
}

/// 一個值寫兩行（`.metric-pair`）：靠右、隔 2；一行照網頁端的 18.8 佔高（那一列 55.6，Flutter 取整數的行高會多 0.4）。
class _Pair extends StatelessWidget {
  const _Pair({required this.first, required this.second});

  final String first;
  final String second;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.end,
    spacing: 2 * cssPx(context),
    children: [
      CssLines(lineHeight: 18.8036, child: Text(first)),
      CssLines(lineHeight: 18.8036, child: Text(second)),
    ],
  );
}
