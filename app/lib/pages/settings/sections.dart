// 設定各類的內容：按「本设备」與「服务器」兩大區拆分原本混頁的設定。小的幾頁（输入、系统通知、通知渠道）寫在這裡，
// 大的各一個檔。
import 'dart:async';

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/widgets.dart';

import '../../cli/index.dart' show clis;
import '../../logic/settings_draft.dart';
import '../../logic/settings_nav.dart';
import '../../platform/platform.dart' show isWebApp;
import '../../state/desktop_notices.dart' show DesktopNotices;
import '../../theme/theme.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import 'agents_page.dart';
import 'appearance_page.dart';
import 'connection_page.dart';
import 'device_page.dart';
import 'lan_page.dart';
import 'logs_page.dart';
import 'machine_page.dart';
import 'memory_page.dart';
import 'notify_channels.dart';
import 'notify_setting.dart';
import 'parser_page.dart';
import 'parts.dart';
import 'performance_page.dart';
import 'plugin_market.dart';
import 'pool_detail.dart';
import 'pool_page.dart';
import 'server_settings.dart';
import 'settings.dart';
import 'theme_store.dart';
import 'update_page.dart';

/// 一類的內容（不含捲動與外框）。[server] 是「服务器」裡直接打開的那一台，[parser] 是「对话解析」裡直接打開的那個 CLI，
/// [plugin] 是從搜尋命中插件子項時直接打開的插件 ID。
/// [agent] 是「Agent」從搜尋直接打開的 CLI 小頁（「claude/model」）。
Widget sectionBody(
  BuildContext context,
  SectionId id, {
  String? server,
  String? parser,
  String? plugin,
  String? agent,
}) => switch (id) {
  SectionId.appearance => const AppearancePage(),
  SectionId.input => const InputPage(),
  SectionId.notify => const SystemNotifyPage(),
  SectionId.performance => const LocalPerformancePage(),
  SectionId.localDevice => const DevicePage(),
  SectionId.savedServers => ServerSettings(initial: server),
  SectionId.about => const UpdatePage(),
  SectionId.themes => const ThemeStorePage(),
  SectionId.plugins => PluginMarketPage(initialPlugin: plugin),
  SectionId.notifyChannels => const NotifyChannelsPage(),
  SectionId.agents => AgentsPage(initial: agent),
  SectionId.parser => ParserSection(initial: parser),
  SectionId.machine => const MachinePage(),
  SectionId.memory => const MemoryPage(),
  SectionId.sharedFolders => const _PoolSectionEntry(),
  SectionId.lan => const LanAccessPage(),
  SectionId.device => const DevicePage(),
  SectionId.servers => ServerSettings(initial: server),
  SectionId.connection => const ConnectionPage(),
  SectionId.update => const UpdatePage(),
  SectionId.metrics => const ServerMetricsPage(),
  SectionId.logs => const LogsPage(),
};

/// 共享文件夹設定入口包裝：處理從 A 端遠端會話同步浮層帶入的 `poolShare`，直接推入對應共享詳情頁，不更動 PoolPage 頁首。
class _PoolSectionEntry extends StatefulWidget {
  const _PoolSectionEntry();

  @override
  State<_PoolSectionEntry> createState() => _PoolSectionEntryState();
}

class _PoolSectionEntryState extends State<_PoolSectionEntry> {
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final pending = SettingsScope.of(context).takePendingPoolShare();
    if (pending != null && pending.id.isNotEmpty) {
      // 只接著打開一次處理頁：電腦上從那裡返回時會重建詳情頁，不能又打開。
      var conflict = pending.conflict;
      bool takeConflict() {
        final take = conflict;
        conflict = false;
        return take;
      }

      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        unawaited(
          openLevel(
            context,
            title: pending.name.isNotEmpty ? pending.name : '共享详情',
            back: '共享文件夹',
            builder: (_) => PoolShareDetailPage(shareId: pending.id, takeConflict: takeConflict),
          ),
        );
      });
    }
  }

  @override
  Widget build(BuildContext context) => const PoolPage();
}

/// 输入（本设备）：回车直接发送、显示终端按键与预览自动加载标注。
class InputPage extends StatefulWidget {
  const InputPage({super.key});

  @override
  State<InputPage> createState() => _InputPageState();
}

class _InputPageState extends State<InputPage> {
  Map<String, String> _bridgeNames = const {};
  var _loadedNames = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final controller = SettingsScope.of(context);
    if (!_loadedNames && controller.prefs.previewBridges.isNotEmpty) {
      _loadedNames = true;
      unawaited(_loadBridgeNames(controller));
    }
  }

  Future<void> _loadBridgeNames(SettingsController controller) async {
    try {
      final list = await controller.localApi.get<List<dynamic>>('/projects');
      if (!mounted) return;
      setState(
        () => _bridgeNames = {
          for (final item in list)
            if (item is Map && item['id'] is String && item['name'] is String)
              item['id'] as String: item['name'] as String,
        },
      );
    } catch (_) {}
  }

  List<Widget> _bridgeRows(SettingsController controller) {
    final prefs = controller.prefs;
    final projects = prefs.previewBridges.toList();
    if (projects.isEmpty) {
      return const [SettingRow(title: '预览自动加载标注', note: '没有项目开着。在预览的标注说明卡上勾选后会列在这里，可以随时关掉')];
    }
    return [
      for (final id in projects)
        SettingSwitch(
          title: '自动加载标注 · ${_bridgeNames[id] ?? '项目'}',
          note: '打开这个项目的开发服务器预览时直接加载 Tap-Code 的标注脚本；关掉后开启标注会先问你',
          value: true,
          onChanged: (on) {
            if (!on) prefs.setBridgeRemembered(id, false);
          },
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.of(context);
    final enter = controller.value<bool>(DraftPref.enterSends);
    final keybar = controller.value<bool>(DraftPref.keybar);
    return ListenableBuilder(
      listenable: controller.prefs,
      builder: (context, _) => SettingsSections(
        children: [
          SettingsSection(
            children: [
              SettingAnchor(
                ids: const {'enter-sends'},
                radius: 0,
                child: SettingSwitch(
                  title: '回车直接发送',
                  note: enter ? 'Shift+回车换行' : '回车换行，点发送键或 ⌘/Ctrl+回车发送',
                  value: enter,
                  onChanged: (on) => controller.stage(DraftPref.enterSends, on),
                ),
              ),
              SettingAnchor(
                ids: const {'keybar'},
                radius: 0,
                child: SettingSwitch(
                  title: '显示终端按键',
                  note: 'Esc、方向键、Ctrl 等手机键盘没有的键',
                  value: keybar,
                  onChanged: (on) => controller.stage(DraftPref.keybar, on),
                ),
              ),
            ],
          ),
          SettingsSection(
            title: '开发预览标注',
            children: [
              for (final row in _bridgeRows(controller))
                SettingAnchor(ids: const {'preview-bridge'}, radius: 0, child: row),
            ],
          ),
        ],
      ),
    );
  }
}

/// 系统通知（本设备）：網頁版用瀏覽器的 Web Push（notify_setting.dart），macOS 版經通知串流顯示本機系統通知
/// （state/desktop_notices.dart）；iOS 等不支援本機系統通知的平台寫明改用伺服器區的「通知渠道」並提供直達入口。
class SystemNotifyPage extends StatelessWidget {
  const SystemNotifyPage({super.key, this.push});

  final PushAccess? push;

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.of(context);
    final push =
        this.push ??
        (isWebApp
            ? PushAccess.browser(controller.localApi)
            : DesktopNotices.instance.supported
            ? PushAccess.desktop(controller.localApi)
            : null);
    if (push != null) {
      return WebNotifySetting(
        access: push,
        enabled: controller.prefs.notify,
        onChange: (on) => controller.note(() => controller.prefs.notify = on),
      );
    }
    final opener = SectionOpener.of(context);
    final canOpenChannels = opener != null && controller.canOpen(SectionId.notifyChannels);
    final isAndroid = !isWebApp && defaultTargetPlatform == TargetPlatform.android;
    final note = isAndroid
        ? 'Android 客户端当前不支持后台系统通知。如需接收锁屏或群消息提醒，可使用 Chrome 打开网页版接收通知，或在服务器区的「通知渠道」中配置 Webhook。会话需要处理时，会话栏与会话内的提示正常显示。'
        : '此客户端不显示系统通知。如需接收锁屏或群消息提醒，请在服务器区的「通知渠道」中配置 Bark 或 Webhook。会话需要处理时，会话栏与会话内的提示正常显示。';
    return SettingsSection(
      children: [
        SettingRow(title: '系统通知', note: note),
        if (canOpenChannels)
          SettingsEntry(icon: TapIcon.bellRing, title: '前往通知渠道', onTap: () => opener(SectionId.notifyChannels)),
      ],
    );
  }
}

/// 通知渠道（服务器）：Bark、Webhook 通知渠道與让 CLI 发出提醒（存於伺服器，所有設備共用）。
class NotifyChannelsPage extends StatelessWidget {
  const NotifyChannelsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final help = TapText.sans(11.6071, height: 19.7321, color: c.fg2);
    final code = TapText.mono(10.6786, color: c.brand);
    final hasChannels = SettingsScope.of(context).localInfo?.can('notifyChannels') == true;
    return SettingsSections(
      children: [
        if (hasChannels) const SettingAnchor(ids: {'notify-channels'}, child: NotifyChannels()),
        SettingAnchor(
          ids: const {'cli-bell'},
          child: SettingsSection(
            title: '让 CLI 发出提醒',
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(setX * k, 11 * k, setX * k, 12 * k),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Tap-Code 只采用 CLI 自己送出的响铃与通知序列，不会修改 CLI 设置。在执行机器上：', style: help),
                    SizedBox(height: 6 * k),
                    for (final (index, cli) in clis.where((cli) => cli.notes.bell != null).indexed)
                      Padding(
                        padding: EdgeInsets.only(top: index > 0 ? 4 * k : 0, left: 4 * k),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            SizedBox(
                              width: 14 * k,
                              child: Text('•', style: help),
                            ),
                            Expanded(
                              child: Text.rich(
                                TextSpan(
                                  children: [
                                    TextSpan(text: '${cli.name}：'),
                                    ...codeSpans(cli.notes.bell!, code),
                                  ],
                                ),
                                style: help,
                              ),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// 「`…`」括起來的畫成程式碼（適配器的說明用這種寫法，Settings.tsx 的 codeText）。
List<InlineSpan> codeSpans(String text, TextStyle code) => [
  for (final (index, part) in text.split('`').indexed)
    if (index.isOdd) TextSpan(text: part, style: code) else TextSpan(text: part),
];
