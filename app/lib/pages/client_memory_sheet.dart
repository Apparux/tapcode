// 本客戶端即時記憶體明細面板（showClientMemorySheet）與內嵌明細區塊（ClientMemoryBreakdown）：
// 顯示程序專用實體記憶體、總常駐 RSS／JS 堆與歷史峰值，以及引擎位圖快取、GPU 資源池上限、保活會話頁與全域快取明細，
// 開啟期間每 2 秒自動刷新，並支援一鍵「释放客户端缓存」。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../logic/machine.dart' show ClientMemoryKind, memoryText;
import '../platform/client_usage.dart' show ClientUsageSampler, createClientUsageSampler;
import '../plugins/lang_convert/load.dart' show ZhTwState;
import '../state/client_memory.dart';
import '../theme/theme.dart';
import '../ui/agent_pages.dart' show DocScroll, SettingsSection, setX;
import '../ui/controls.dart' show TapButton, TouchHitPad;
import '../ui/form.dart' show cssPx;
import '../ui/icon.dart';
import '../ui/sheet.dart' show showSheet;
import '../ui/toast.dart' show showToast;
import 'settings/parts.dart' show CredBadge, FactRow, SettingsSections;

const _tabular = [FontFeature.tabularFigures()];
const _mb = 1024 * 1024;

String _formatBytes(int bytes) {
  if (bytes <= 0) return '0 KB';
  if (bytes >= _mb) {
    final value = bytes / _mb;
    return '${value >= 100 ? value.toStringAsFixed(0) : value.toStringAsFixed(1)} MB';
  }
  final kb = (bytes / 1024).round();
  return '${kb < 1 ? 1 : kb} KB';
}

String _formatMbCap(int bytes) {
  if (bytes <= 0) return '0 MB';
  final mb = bytes / _mb;
  return mb == mb.roundToDouble() ? '${mb.round()} MB' : '${mb.toStringAsFixed(1)} MB';
}

String _zhTwStateLabel(ZhTwState state) => switch (state) {
  ZhTwState.ready => '已加载',
  ZhTwState.loading => '正在加载',
  ZhTwState.failed => '加载失败',
  ZhTwState.idle => '未加载',
};

/// 打開「客户端内存明细」面板（手機右滑推入整頁，電腦置中對話框）。
Future<void> showClientMemorySheet(BuildContext context) => showSheet<void>(
  context,
  title: '客户端内存明细',
  builder: (context) => const ClientMemorySheet(),
);

class ClientMemorySheet extends StatelessWidget {
  const ClientMemorySheet({super.key});

  @override
  Widget build(BuildContext context) => const DocScroll(
    top: 14,
    children: [ClientMemoryBreakdown()],
  );
}

/// 可嵌入面板或「设置 → 本设备 → 性能」頁的即時客戶端記憶體明細與快取釋放區塊。
class ClientMemoryBreakdown extends StatefulWidget {
  const ClientMemoryBreakdown({
    super.key,
    this.pollInterval = const Duration(seconds: 2),
  });

  final Duration pollInterval;

  @override
  State<ClientMemoryBreakdown> createState() => _ClientMemoryBreakdownState();
}

class _ClientMemoryBreakdownState extends State<ClientMemoryBreakdown> with WidgetsBindingObserver {
  late final ClientUsageSampler _sampler;
  late ClientMemorySnapshot _snapshot;
  Timer? _timer;
  var _tickerEnabled = true;
  var _backgrounded = false;

  static bool _isHiddenLifecycle(AppLifecycleState? state) => switch (state) {
    AppLifecycleState.hidden || AppLifecycleState.paused || AppLifecycleState.detached => true,
    _ => false,
  };

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _backgrounded = _isHiddenLifecycle(WidgetsBinding.instance.lifecycleState);
    _sampler = createClientUsageSampler();
    _snapshot = ClientMemoryRegistry.instance.collectSnapshot(usage: _sampler.sample());
    _syncTimer();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final enabled = TickerMode.valuesOf(context).enabled;
    if (enabled != _tickerEnabled) {
      _tickerEnabled = enabled;
      _syncTimer();
    }
  }

  @override
  void didUpdateWidget(covariant ClientMemoryBreakdown oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pollInterval != widget.pollInterval) {
      _timer?.cancel();
      _timer = null;
      _syncTimer();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final hidden = _isHiddenLifecycle(state);
    if (hidden != _backgrounded) {
      _backgrounded = hidden;
      _syncTimer();
      if (!hidden && mounted) _refresh();
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _timer = null;
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _syncTimer() {
    final shouldPoll = _tickerEnabled && !_backgrounded;
    if (!shouldPoll) {
      _timer?.cancel();
      _timer = null;
      return;
    }
    _timer ??= Timer.periodic(widget.pollInterval, (_) {
      if (mounted) _refresh();
    });
  }

  void _refresh() {
    setState(() {
      _snapshot = ClientMemoryRegistry.instance.collectSnapshot(usage: _sampler.sample());
    });
  }

  void _releaseCaches() {
    ClientMemoryRegistry.instance.releaseCaches();
    final after = ClientMemoryRegistry.instance.collectSnapshot(usage: _sampler.sample());
    setState(() => _snapshot = after);
    final String? note;
    if (after.privateMemory != null) {
      final rssPart = after.memory != null ? ' · 总驻留 ${memoryText(after.memory!)}' : '';
      note = '当前专用内存 ${memoryText(after.privateMemory!)}$rssPart';
    } else if (after.memory != null) {
      note = '当前内存占用 ${memoryText(after.memory!)}';
    } else {
      note = null;
    }
    showToast(
      context,
      '已释放客户端缓存',
      note: note,
      success: true,
      close: '关闭提示',
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final s = _snapshot;
    final isWebHeap = s.memoryKind == ClientMemoryKind.jsHeap && !s.usage.cpuSupported;

    return SettingsSections(
      children: [
        SettingsSection(
          title: '进程内存概览',
          note: isWebHeap
              ? '网页端仅统计当前浏览器提供的 JavaScript 堆内存，不包含浏览器渲染进程与画布显存。'
              : '专用物理内存统计当前客户端独占的内存页（macOS／iOS 为 phys_footprint，Windows 为 PrivateUsage，'
                    'Linux／Android 为匿名与私有页）；进程总驻留（RSS）包含系统共享库与字体映射，因此数值高于专用物理内存。',
          children: isWebHeap
              ? [
                  FactRow(
                    label: 'JS 堆已用内存',
                    value: s.memory != null ? memoryText(s.memory!) : '浏览器不提供',
                  ),
                  FactRow(
                    label: 'JS 堆已分配总量',
                    value: s.peakMemory != null ? memoryText(s.peakMemory!) : '浏览器不提供',
                  ),
                ]
              : [
                  FactRow(
                    label: '专用物理内存',
                    value: s.privateMemory != null ? memoryText(s.privateMemory!) : '当前系统未提供',
                  ),
                  FactRow(
                    label: '进程总驻留（RSS）',
                    value: s.memory != null ? memoryText(s.memory!) : '当前系统未提供',
                  ),
                  FactRow(
                    label: '历史峰值',
                    value: s.peakMemory != null ? memoryText(s.peakMemory!) : '当前系统未提供',
                  ),
                ],
        ),
        SettingsSection(
          title: '保活会话页（${s.sessions.length} / $mountedSessionLimit）',
          note: '客户端最多同时保留 $mountedSessionLimit 个会话画面在内存中保活；切换至后台的对话会话自动收敛终端缓冲与排版段落。',
          children: [
            if (s.sessions.isEmpty)
              const FactRow(
                label: '当前挂载会话',
                value: '0 / $mountedSessionLimit 个',
              )
            else ...[
              FactRow(
                label: '挂载资源汇总',
                value:
                    '终端 ${s.totalTerminalLines} 行 · 排版 ${s.totalTerminalParagraphs} 段 · '
                    '事件 ${s.totalTranscriptEvents} 条',
              ),
              for (final item in s.sessions)
                _MountedSessionMemoryRow(key: ValueKey('mem-session:${item.id}'), item: item),
            ],
          ],
        ),
        SettingsSection(
          title: '内部模块实时明细',
          children: [
            FactRow(
              label: '引擎解码位图缓存',
              value:
                  '${s.imageCacheCount} / ${s.imageCacheMaxCount} 张 · '
                  '${_formatBytes(s.imageCacheBytes)} / ${_formatMbCap(s.imageCacheMaxBytes)}',
            ),
            if (s.skiaCacheLimitBytes != null)
              FactRow(
                label: 'GPU 资源池上限',
                value: _formatMbCap(s.skiaCacheLimitBytes!),
              ),
            FactRow(
              label: '对话缩略图缓存',
              value: '${s.chatThumbCount} 张 · ${_formatBytes(s.chatThumbBytes)}',
            ),
            FactRow(
              label: '目录树缓存',
              value: '${s.filesCacheEntries} 项 · ${s.filesCachePaths} 个路径',
            ),
            FactRow(
              label: '代码高亮缓存',
              value: '${s.highlightEntries} 段 · 已加载 ${s.highlightLoadedLanguages} / 39 种语言',
            ),
            FactRow(
              label: '搜索与历史缓存',
              value: '搜索 ${s.searchCacheEntries} 条 · 历史 ${s.historyCacheEntries} 条',
            ),
            FactRow(
              label: '简繁转换词典',
              value: _zhTwStateLabel(s.zhTwState),
            ),
            FactRow(
              label: '多服务器与会话对象',
              value:
                  '${s.connectedSpaces} 台已连接 · 共 ${s.totalSessions} 个会话'
                  '${s.openTabCount > 0 ? ' · ${s.openTabCount} 个标签' : ''}',
            ),
          ],
        ),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 8 * k,
          children: [
            TouchHitPad(
              minWidth: 38,
              minHeight: 38,
              child: TapButton(
                label: '释放客户端缓存',
                icon: TapIcon.refreshCw,
                onPressed: _releaseCaches,
              ),
            ),
            Text(
              '清理引擎解码位图、对话缩略图、目录树、代码高亮、搜索与历史缓存，并收敛后台会话的终端缓冲与已发送附件暂存；当前显示中的会话与草稿不受影响。',
              style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg),
            ),
          ],
        ),
      ],
    );
  }
}

class _MountedSessionMemoryRow extends StatelessWidget {
  const _MountedSessionMemoryRow({super.key, required this.item});

  final ClientSessionMemorySnapshot item;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final title = item.title.trim().isEmpty ? '会话' : item.title.trim();
    final modeText = item.terminalShown ? '终端' : '对话';
    final roleText = item.current ? '当前' : '后台';
    final subStyle = TapText.sans(11.1429, height: 16.7143, color: c.mutedFg).copyWith(fontFeatures: _tabular);
    final line1 = '终端缓冲 ${item.terminalLines} / ${item.terminalMaxLines} 行 · C++ 排版段落 ${item.terminalParagraphs}';
    final line2 = '对话事件 ${item.transcriptEvents} 条 · 上传缓存 ${_formatBytes(item.uploadedBytes)}';
    final line3 =
        'WebView ${item.webViewMounted ? '已挂载' : '未挂载'} · 附属终端 ${item.shellMounted ? '已挂载' : '未挂载'}';

    return Semantics(
      container: true,
      label: '$title（$roleText，$modeText） $line1，$line2，$line3',
      excludeSemantics: true,
      child: Padding(
        padding: EdgeInsets.symmetric(vertical: 10 * k, horizontal: setX * k),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 3 * k,
          children: [
            Row(
              spacing: 8 * k,
              children: [
                Flexible(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(13, height: 19.5, weight: FontWeight.w500, color: c.fg),
                  ),
                ),
                CredBadge(text: roleText),
                Expanded(
                  child: Text(
                    '$modeText · ${item.agent}',
                    textAlign: TextAlign.right,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(11.6071, height: 17.4107, color: c.fg2),
                  ),
                ),
              ],
            ),
            Text(line1, style: subStyle),
            Text(line2, style: subStyle),
            Text(line3, style: subStyle),
          ],
        ),
      ),
    );
  }
}
