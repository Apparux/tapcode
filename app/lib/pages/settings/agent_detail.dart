// 設定 → Agent → 某個 CLI（web/src/AgentDetail.tsx 的 AgentDetail、AgentHead、StaleBanner）：目錄式。總覽頂上是狀態與
// 版本（可以更新），下面「设置」一列一項、寫著現在用的是什麼，點進去是只管那一件事的小頁面（各 CLI 的在 lib/cli/
// 的 `<id>_pages.dart`，改了就存回 CLI 的設定檔）；「进阶」放对话解析、Tap-Code 的 hook、多组配置、程序與加進來的 CLI 的
// 命令。改了以後運行中的會話要重新連接時，頂上就地提示。
// 手機上每一層是推入的一頁（標題列寫名稱、左上返回）；電腦上在右邊那一欄裡換，小頁面自己寫標題。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../api/api.dart' show ApiError;
import '../../api/models.dart' show Json, Session;
import '../../cli/settings_pages.dart';
import '../../logic/agent_files.dart' show when;
import '../../logic/agent_hooks.dart';
import '../../logic/agent_kinds.dart' show hasTranscript;
import '../../logic/agent_launch.dart';
import '../../logic/agent_profiles.dart';
import '../../logic/cpa_quota.dart' show cpaHostOf;
import '../../logic/settings_nav.dart' show AgentPages, SectionId, agentLabel;
import '../../logic/title.dart' show displayTitle;
import '../../plugins/host.dart' show cpaQuotaPlugin;
import '../../theme/theme.dart';
import '../../ui/agent_icon.dart';
import '../../ui/agent_pages.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/press_fill.dart';
import 'agent_accounts.dart';
import 'agent_command.dart';
import 'agent_cpa_page.dart';
import 'agent_hooks_page.dart';
import 'agent_install.dart';
import 'agent_models_section.dart';
import 'agent_paths.dart';
import 'agent_profiles_page.dart';
import 'agent_scope.dart';
import 'agent_version.dart';
import 'appearance_page.dart' show SectionOpener;
import 'parser_page.dart' show ParserPage;
import 'parts.dart' show SettingRow, SettingsSeg;
import 'settings.dart';

/// 小頁面的名稱（標題列照它寫；AgentDetail.tsx 的 AGENT_PAGES）。
const agentPages = <String, String>{
  'connection': '连线',
  'model': '模型',
  'permissions': '权限',
  'env': '环境变量',
  'other': '其他',
  'provider': '供应者',
  'approval': '审批与沙箱',
  'profiles': '多组配置',
  'hooks': 'Tap-Code 的 hook',
  'cpa': '账号池额度 (CPA)',
  'program': '程序',
  'notes': '更新说明',
  'command': '命令',
};

/// 總覽「设置」那幾列左邊的圖示（照小頁的鍵；沒列的不畫）：一眼分得出連線、模型、權限這幾類。
const _pageIcons = <String, TapIcon>{
  'connection': TapIcon.plug,
  'provider': TapIcon.server,
  'model': TapIcon.brain,
  'permissions': TapIcon.shieldCheck,
  'approval': TapIcon.shieldQuestion,
  'env': TapIcon.codeXml,
  'other': TapIcon.slidersHorizontal,
};

/// 設定開著時這個 CLI 的那一份（總覽與小頁面共用；跟著設定一起收掉）。
AgentScope agentScopeOf(SettingsController controller, String id) =>
    controller.extras.putIfAbsent('agent:${controller.viewed}:$id', () => AgentScope(controller: controller, id: id))
        as AgentScope;

/// 打開某個 CLI 的總覽（從 CLI 清單、添加與檢測之後）。[page] 給了時接著打開那一頁（手機上搜尋直達；電腦上由
/// [agentTrail] 一次放進右邊那一欄）；[epoch] 見 [openLevel]。
Future<void> openAgent(BuildContext context, String id, {String? page, int? epoch}) {
  final scope = agentScopeOf(SettingsScope.read(context), id);
  return openLevel(
    context,
    title: scope.name,
    back: 'Agent',
    epoch: epoch,
    builder: (_) => AgentDetail(scope: scope, initialPage: page),
  );
}

/// 搜尋直達某個 CLI 的小頁（「claude/model」）時，電腦上右邊那一欄依序要放的幾層：總覽，再來是那一頁。
List<({String title, WidgetBuilder builder})> agentTrail(SettingsController controller, String target) {
  final [id, ...rest] = target.split('/');
  final scope = agentScopeOf(controller, id);
  final page = rest.firstOrNull;
  return [
    (title: scope.name, builder: (_) => AgentDetail(scope: scope)),
    if (page != null && agentPages[page] != null)
      (title: agentPages[page]!, builder: (_) => AgentSubpage(scope: scope, page: page)),
  ];
}

/// 搜尋能直達的各 CLI 小頁：這台讀得到設定檔時，有自己設定頁的 CLI 的那幾頁（與總覽「设置」那幾列相同）。
List<AgentPages> searchableAgentPages(SettingsController controller) {
  final info = controller.scopedInfo;
  if (info == null || !info.can('agentFiles')) return const [];
  return [
    for (final agent in info.agents)
      if (settingsPagesOf(agent.id) case final own?)
        (
          id: agent.id,
          name: agentLabel(agent.id, agent.name),
          pages: [
            for (final page in own.pages.keys)
              if (agentPages[page] case final label?) (page: page, label: label),
          ],
        ),
  ];
}

/// 手機上推入的一頁自己捲動；電腦上右邊那一欄已經會捲。
Widget _level(BuildContext context, Widget child) =>
    SplitLevels.of(context) == null ? SettingsScroll(child: child) : child;

/// 狀態一行：版本、登入狀態；找不到程序、讀不出來時照實說（AgentDetail.tsx 的 statusText）。
String agentStatusText({required bool available, Map<String, dynamic>? status}) {
  if (!available) return '执行机器上未找到';
  if (status == null) return '';
  final version = status['version'];
  final auth = status['auth'];
  return [
    if (version is String && version.isNotEmpty) 'v$version',
    if (auth is Map && auth['text'] is String && (auth['text'] as String).isNotEmpty) auth['text'] as String,
  ].join(' · ');
}

/// 對話解析那一列（parserApi.ts 的 parserSummary、unknownKinds）。
int _unknownKinds(Map<String, dynamic>? parser) {
  final census = parser?['census'];
  if (census is! Map || census['kinds'] is! List) return 0;
  return (census['kinds'] as List).where((kind) => kind is Map && kind['state'] == 'unknown').length;
}

String _parserSummary(Map<String, dynamic> parser) {
  if (parser['census'] == null) return 'v${parser['version']} · 尚未体检';
  final unknown = _unknownKinds(parser);
  return 'v${parser['version']} · ${unknown > 0 ? '$unknown 种未识别' : '全部可识别'}';
}

class AgentDetail extends StatefulWidget {
  const AgentDetail({super.key, required this.scope, this.initialPage});

  final AgentScope scope;

  /// 一打開就接著推入的小頁（手機上搜尋直達）。
  final String? initialPage;

  @override
  State<AgentDetail> createState() => _AgentDetailState();
}

class _AgentDetailState extends State<AgentDetail> {
  AgentScope get scope => widget.scope;
  var _savingNoTui = false;
  String? _noTuiError;
  var _savingTaskTools = false;
  String? _taskToolsError;

  @override
  void initState() {
    super.initState();
    // 再打開時狀態重讀一次（網頁端的快取 30 秒就算舊）；對話解析在另一類裡維護，回來時一起重讀。
    if (scope.status != null && !scope.statusLoading) unawaited(scope.loadStatus());
    if (scope.parser != null) unawaited(scope.loadParser());
    final page = widget.initialPage;
    if (page != null && agentPages[page] != null) {
      final epoch = navEpochOf(context);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _go(page, epoch: epoch);
      });
    }
  }

  String _noTuiNote(String id, bool enabled) {
    if (!enabled) return '已关闭。启动时不做处理，沿用 CLI 默认终端显示方式。';
    return switch (id) {
      'codex' => '默认开启。启动时附加 --no-alt-screen，禁用备用屏幕并保留终端滚动历史；关闭后不做处理。',
      'claude' => '默认开启。启动时禁用备用屏幕全屏渲染器，保留终端滚动历史；关闭后不做处理。',
      'agy' => '默认开启。启动时将本次会话的 altScreenMode 设为 never，禁用备用屏幕；关闭后不做处理。',
      _ => '默认开启。以非全屏方式启动并保留终端滚动历史；关闭后不做处理。',
    };
  }

  /// 「任务清单」開關底下的說明：CLI 新版預設不提供任務清單工具，打開後 Tap-Code 啟動時加上哪一項。
  String _taskToolsNote(String id, bool enabled) {
    final (flag, why) = switch (id) {
      'claude' => ('环境变量 CLAUDE_CODE_ENABLE_TODO_TOOLS=1', 'Claude Code 用 Claude 5 系列模型时默认不提供任务清单工具'),
      'codex' => ('参数 -c tools.update_plan.enabled=true', 'Codex 0.177 起默认不提供计划工具 update_plan'),
      _ => ('任务清单工具的开关', 'CLI 默认不提供任务清单工具'),
    };
    return enabled ? '已开启。启动时加上$flag，模型可以列出任务清单，进度显示在输入框上方；正在运行的会话重新连接后生效。' : '默认关闭。$why，输入框上方不会出现任务清单；开启后启动时加上$flag。';
  }

  Future<void> _toggleTaskTools(bool enabled) async {
    if (_savingTaskTools) return;
    setState(() {
      _savingTaskTools = true;
      _taskToolsError = null;
    });
    try {
      final next = await scope.api.put<Json>('${scope.path}/task-tools', {'enabled': enabled});
      scope.putAgent(next);
    } on Object catch (error) {
      if (mounted) {
        setState(() => _taskToolsError = error is ApiError ? error.message : '$error');
      }
    } finally {
      if (mounted) {
        setState(() => _savingTaskTools = false);
      }
    }
  }

  Future<void> _toggleNoTui(bool enabled) async {
    if (_savingNoTui) return;
    setState(() {
      _savingNoTui = true;
      _noTuiError = null;
    });
    try {
      final next = await scope.api.put<Json>('${scope.path}/no-tui', {'enabled': enabled});
      scope.putAgent(next);
    } on Object catch (error) {
      if (mounted) {
        setState(() => _noTuiError = error is ApiError ? error.message : '$error');
      }
    } finally {
      if (mounted) {
        setState(() => _savingNoTui = false);
      }
    }
  }

  void _go(String page, {int? epoch}) => openLevel(
    context,
    title: agentPages[page]!,
    back: scope.name,
    epoch: epoch,
    builder: (_) => AgentSubpage(scope: scope, page: page),
  );

  /// 對話解析在設定第一層的「对话解析」裡維護：換到那一類並打開這個 CLI 的那一頁（電腦上左邊跟著換，
  /// 手機上返回回到設定首頁）。不在設定裡（沒有換類的入口）時才在這裡推入。
  void _parser() {
    final open = SectionOpener.of(context);
    if (open != null && scope.controller.canOpen(SectionId.parser)) {
      open(SectionId.parser, parser: scope.id);
      return;
    }
    _parserHere();
  }

  void _parserHere() => openLevel(
    context,
    title: '对话解析',
    back: scope.name,
    builder: (inner) => _level(
      inner,
      ParserPage(
        agent: scope.agent,
        onChanged: () {
          unawaited(scope.loadParser());
          unawaited(scope.loadStatus());
        },
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([scope, scope.controller.prefs, cpaQuotaPlugin, ?scope.doc]),
    builder: (context, _) {
      final c = TapTheme.colorsOf(context);
      final k = cssPx(context);
      final agent = scope.agent;
      final cli = scope.cli;
      final checks = scope.can('agentChecks');
      final files = scope.can('agentFiles');
      final reads = checks && hasTranscript(agent.id);
      final own = settingsPagesOf(agent.id);
      final doc = scope.doc;
      final name = scope.name;
      final docFile = scope.file(scope.docId);

      Widget? fileRow(String id, String label, {bool icons = false}) {
        final entry = scope.file(id);
        if (entry == null) return null;
        return Entry(
          key: ValueKey('file:$id'),
          icon: icons ? TapIcon.fileText : null,
          label: label,
          value: entry.exists
              ? '${entry.label}${entry.modified != null && entry.modified != 0 ? ' · 修改于 ${when(entry.modified!)}' : ''}'
              : (id == scope.docId || label == entry.label ? '尚未创建，点击新建' : '${entry.label} · 尚未创建，点击新建'),
          onTap: () => scope.editFile(context, entry),
        );
      }

      final rows = doc == null ? null : own?.rows(doc, scope.current);
      final broken = doc == null ? '' : (doc.loadError ?? own?.broken(doc) ?? '');
      final hooks = scope.hooks;
      final profiles = agentProfiles(agent.json);
      final parser = scope.parser;
      final statusParser = scope.status?['parser'];
      final defaultName = profiles.where((item) => item.id == agent.defaultProfile).firstOrNull?.name ?? '默认';

      return _level(
        context,
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            StaleBanner(scope: scope),
            _AgentHead(
              scope: scope,
              profileName: defaultName,
              profileCount: profiles.length,
              onProfiles: () => _go('profiles'),
            ),
            // 執行機器上找不到程序：接好的 CLI 可以直接安裝。
            if (checks && !agent.available && scope.can('agentInstall') && cli != null) InstallSection(scope: scope),
            if (checks && agent.available)
              VersionSection(scope: scope, onNotes: () => _go('notes'), onParser: reads ? _parser : null),
            if (scope.statusError != null)
              Padding(
                padding: EdgeInsets.fromLTRB(setX * k, 10 * k, setX * k, 0),
                child: Semantics(
                  liveRegion: true,
                  child: Text(scope.statusError!, style: TapText.sans(11.6071, height: 17.4107, color: c.destructive)),
                ),
              ),
            if (scope.supportsAccounts) AgentAccountsSection(scope: scope),
            if (files && cli != null) ...[
              SizedBox(height: 22 * k),
              SettingsSection(
                title: '设置',
                note: DocNote('$name 的设置（${docFile?.path ?? ''}），在终端中直接使用 $name 时同样生效。点击各项可修改，更改自动保存。'),
                children: [
                  if (broken.isNotEmpty)
                    Entry(
                      icon: TapIcon.triangleAlert,
                      label: '设置文件',
                      value: '$broken，点击修复',
                      warn: true,
                      onTap: () {
                        if (docFile != null) scope.editFile(context, docFile);
                      },
                    )
                  else if (rows != null)
                    for (final row in rows)
                      Entry(
                        key: ValueKey('row:${row.page}'),
                        icon: _pageIcons[row.page],
                        label: row.label,
                        value: row.value,
                        onTap: () => _go(row.page),
                      )
                  else if (own != null)
                    const SettingsLoading(rows: 2, inCard: true),
                  for (final (id, label) in cli.settingsFiles) ?fileRow(id, label, icons: true),
                  ?fileRow(scope.docId, '原文', icons: true),
                ],
              ),
            ],
            if (files && cli == null && scope.files.isNotEmpty) ...[
              SizedBox(height: 22 * k),
              SettingsSection(
                title: '设置文件',
                note: DocNote('$name 的设置文件，点击打开编辑。'),
                children: [
                  for (final entry in scope.files)
                    ?fileRow(entry.id, entry.note.split('：').first.isEmpty ? entry.label : entry.note.split('：').first),
                ],
              ),
            ],
            if (agent.id == 'agy') ...[
              SizedBox(height: 22 * k),
              SettingsSection(
                title: '会话默认',
                note: const DocNote('新建 Antigravity 会话未单独指定时，默认带入此上下文上限；达到此上限时，Antigravity 会自动压缩对话。'),
                children: [
                  SettingRow(
                    title: '默认上下文上限',
                    trailing: SettingsSeg<int?>(
                      label: '默认上下文上限',
                      value: scope.controller.prefs.agentDefaultContextWindow('agy'),
                      options: const [(null, '不设'), (200000, '200K'), (500000, '500K'), (1000000, '1M')],
                      onChanged: (value) => scope.controller.prefs.setAgentDefaultContextWindow('agy', value),
                    ),
                  ),
                ],
              ),
            ],
            SizedBox(height: 22 * k),
            SettingsSection(
              title: '运行与维护',
              children: [
                if (agent.noTui case final noTui?)
                  SettingSwitch(
                    key: const ValueKey('row:no-tui'),
                    title: '非 TUI 模式',
                    note: _noTuiError != null ? '保存失败：$_noTuiError' : _noTuiNote(agent.id, noTui),
                    value: noTui,
                    onChanged: _savingNoTui ? null : (on) => unawaited(_toggleNoTui(on)),
                  ),
                if (agent.taskTools case final taskTools?)
                  SettingSwitch(
                    key: const ValueKey('row:task-tools'),
                    title: '任务清单',
                    note: _taskToolsError != null ? '保存失败：$_taskToolsError' : _taskToolsNote(agent.id, taskTools),
                    value: taskTools,
                    onChanged: _savingTaskTools ? null : (on) => unawaited(_toggleTaskTools(on)),
                  ),
                if (reads)
                  Entry(
                    label: '对话解析',
                    value: parser != null
                        ? _parserSummary(parser)
                        : statusParser is Map
                        ? 'v${statusParser['version']}'
                        : '',
                    warn: _unknownKinds(parser) > 0 || (statusParser is Map && statusParser['newer'] == true),
                    onTap: _parser,
                  ),
                if (cli != null)
                  Entry(
                    label: 'Tap-Code 的 hook',
                    value: hooks != null ? hooksSummary(hooks) : '',
                    warn: hooks != null && hooksWarn(hooks, scope.sessions, agent.id),
                    onTap: () => _go('hooks'),
                  ),
                if (cpaQuotaPlugin.value)
                  Entry(
                    label: '账号池额度 (CPA)',
                    value: switch (scope.cpa) {
                      final cfg? when cfg.configured && cfg.enabled => '已启用 · ${cpaHostOf(cfg.url)}',
                      final cfg? when cfg.configured => '已停用 · ${cpaHostOf(cfg.url)}',
                      _ => '未配置',
                    },
                    onTap: () => _go('cpa'),
                  ),
                Entry(
                  label: '程序',
                  value: agent.available ? agent.executable : '未找到，点击指定',
                  mono: agent.available,
                  warn: !agent.available,
                  onTap: () => _go('program'),
                ),
                if (agent.added case final added?)
                  Entry(label: '命令', value: added.command, mono: true, onTap: () => _go('command')),
              ],
            ),
          ],
        ),
      );
    },
  );
}

/// 總覽底下的一頁（AgentDetail.tsx 裡 `opened && AGENT_PAGES[opened]` 那一段）。
class AgentSubpage extends StatelessWidget {
  const AgentSubpage({super.key, required this.scope, required this.page});

  final AgentScope scope;
  final String page;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final desktop = SplitLevels.of(context) != null;
    final ownPage = settingsPagesOf(scope.id)?.pages[page];
    final doc = scope.doc;
    return _level(
      context,
      ListenableBuilder(
        listenable: scope,
        builder: (context, _) {
          final agent = scope.agent;
          final settingsFile = scope.file(scope.docId);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 電腦上自己寫標題（手機在標題列）。
              if (desktop)
                Padding(
                  padding: EdgeInsets.fromLTRB((setX + 1) * k, 0, (setX + 1) * k, 12 * k),
                  child: Semantics(
                    header: true,
                    child: Text(
                      agentPages[page] ?? '',
                      style: TapText.sans(14.8571, height: 22.2857, weight: FontWeight.w600, color: c.fg),
                    ),
                  ),
                ),
              StaleBanner(scope: scope),
              if (ownPage != null && doc != null)
                ownPage(
                  PageProps(
                    doc: doc,
                    api: scope.api,
                    current: scope.current,
                    onEditFile: () {
                      if (settingsFile != null) scope.editFile(context, settingsFile);
                    },
                    editFileFrom: (at) {
                      if (scope.file(scope.docId) case final file?) unawaited(scope.editFile(at, file));
                    },
                  ),
                ),
              if (page == 'model' && scope.cli != null) ...[
                SizedBox(height: 22 * k),
                AgentModelCatalogSection(scope: scope),
              ],
              if (page == 'hooks') AgentHooksPage(scope: scope),
              if (page == 'profiles') ProfilesPage(scope: scope),
              if (page == 'cpa') AgentCpaPage(scope: scope),
              // `.agent-page > .settings-section { margin-top: 22px }`（其他幾頁自己帶）。
              if (page == 'program')
                Padding(
                  padding: EdgeInsets.only(top: 22 * k),
                  child: SettingsSection(
                    card: false,
                    note: agent.added != null
                        ? null
                        : const DocNote('自动在 PATH 与 nvm、npm、bun、~/.local/bin 等常见位置查找，也可以手动指定'),
                    children: [AgentPathItem(scope: scope)],
                  ),
                ),
              if (page == 'notes') ReleaseNotesPage(scope: scope),
              if (page == 'command' && agent.added != null)
                Padding(
                  padding: EdgeInsets.only(top: 22 * k),
                  child: CommandItem(
                    scope: scope,
                    // 移除之後回到 CLI 清單：先收起這一頁，再收起它的總覽。
                    onRemoved: () {
                      closeLevel(context);
                      closeLevel(context);
                    },
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

/// 頂上：大圖示、名稱與版本、登入狀態與多組配置捷徑（`.agent-head`）。
class _AgentHead extends StatelessWidget {
  const _AgentHead({
    required this.scope,
    required this.profileName,
    required this.profileCount,
    required this.onProfiles,
  });

  final AgentScope scope;
  final String profileName;
  final int profileCount;
  final VoidCallback onProfiles;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final agent = scope.agent;
    final status = scope.status;
    final auth = status?['auth'] is Map ? status!['auth'] as Map : null;
    final version = status?['version'];
    final meta = TapText.sans(11.6071, height: 17.4107, color: c.mutedFg);
    Widget line(String text, {TapIcon? icon, Color? color, bool spin = false}) => Row(
      mainAxisSize: MainAxisSize.min,
      spacing: 5 * k,
      children: [
        if (spin) Spinner(size: 13 * k, color: color ?? c.mutedFg),
        if (icon != null) TapIconView(icon, size: 13 * k, color: color ?? c.mutedFg),
        Flexible(
          child: Text(text, style: meta.copyWith(color: color)),
        ),
      ],
    );
    final Widget state;
    if (!agent.available) {
      state = line('执行机器上未找到', icon: TapIcon.circleAlert, color: c.warning);
    } else if (scope.statusLoading && scope.can('agentChecks')) {
      state = line('正在检查版本与登录状态…', spin: true);
    } else if (auth != null) {
      final ok = auth['ok'] == true;
      state = line(
        '${auth['text'] ?? ''}',
        icon: ok ? TapIcon.circleCheck : TapIcon.circleAlert,
        color: ok ? c.success : c.warning,
      );
    } else {
      state = line('已检测到');
    }
    final multi = profileCount > 1;
    final profileText = multi ? '配置：$profileName（$profileCount 组）' : '多组配置：$profileName';
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: (setX + 1) * k),
      child: Row(
        spacing: 14 * k,
        children: [
          Container(
            width: 52 * k,
            height: 52 * k,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: c.surface,
              border: Border.all(color: c.border, width: k),
              borderRadius: BorderRadius.circular(14 * k),
            ).shadowed(TapTheme.of(context).shadows.cardShadow, TapTheme.of(context).shadows.cardInset, scale: k),
            child: ExcludeSemantics(
              child: AgentIcon(agent.id, size: 30 * k, name: agent.name),
            ),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Semantics(
                  header: true,
                  child: Wrap(
                    crossAxisAlignment: WrapCrossAlignment.end,
                    spacing: 8 * k,
                    runSpacing: 4 * k,
                    children: [
                      Text(
                        scope.name,
                        style: TapText.sans(14.8571, height: 22.2857, weight: FontWeight.w600, color: c.fg),
                      ),
                      if (version is String && version.isNotEmpty)
                        Padding(
                          padding: EdgeInsets.only(bottom: 2 * k),
                          child: Text(
                            'v$version',
                            style: TapText.sans(
                              11.1429,
                              height: 16.7143,
                              color: c.mutedFg,
                            ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                          ),
                        ),
                    ],
                  ),
                ),
                SizedBox(height: 4 * k),
                Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 8 * k,
                  runSpacing: 4 * k,
                  children: [
                    state,
                    FocusTap(
                      onTap: onProfiles,
                      radius: TapSizes.radiusPill,
                      unit: k,
                      child: Semantics(
                        container: true,
                        button: true,
                        label: '打开多组配置，当前使用$profileName',
                        excludeSemantics: true,
                        onTap: onProfiles,
                        child: TouchHitPad(
                          minHeight: 36,
                          child: PressFill(
                            onTap: onProfiles,
                            radius: TapSizes.radiusPill,
                            child: Container(
                              padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 2 * k),
                              decoration: BoxDecoration(
                                color: multi ? c.brandSoft : c.muted,
                                border: Border.all(color: multi ? c.brand.withValues(alpha: 0.3) : c.border, width: k),
                                borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                spacing: 4 * k,
                                children: [
                                  TapIconView(
                                    TapIcon.slidersHorizontal,
                                    size: 11.5 * k,
                                    color: multi ? c.brand : c.mutedFg,
                                  ),
                                  Flexible(
                                    child: Text(
                                      profileText,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TapText.sans(
                                        10.6786,
                                        height: 15.5,
                                        weight: FontWeight.w500,
                                        color: multi ? c.brand : c.fg2,
                                      ),
                                    ),
                                  ),
                                  TapIconView(TapIcon.chevronRight, size: 12 * k, color: multi ? c.brand : c.mutedFg),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 改了設定以後：這個 CLI 還在用舊設定的運行中會話，就地提示、一鍵重新連接，並支援展開列出受阻會話直跳且如實顯示錯誤。
class StaleBanner extends StatefulWidget {
  const StaleBanner({super.key, required this.scope});

  final AgentScope scope;

  @override
  State<StaleBanner> createState() => _StaleBannerState();
}

class _StaleBannerState extends State<StaleBanner> {
  var _busy = false;
  var _expanded = false;
  String? _error;

  Future<void> _reconnect() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.scope.api.post<Map<String, dynamic>>('${widget.scope.path}/reconnect');
    } on Object catch (error) {
      if (mounted) {
        setState(() => _error = error is ApiError ? error.message : '$error');
      }
    }
    if (mounted) setState(() => _busy = false);
  }

  void _openSession(Session session) {
    final open = widget.scope.controller.onOpenSession;
    if (open == null) return;
    final close = SettingsLevel.of(context)?.onClose;
    if (close != null) {
      close();
    } else {
      Navigator.of(context).maybePop();
    }
    open(session);
  }

  @override
  Widget build(BuildContext context) {
    final stale = staleSessions(widget.scope.sessions, widget.scope.id);
    if (stale.isEmpty) return const SizedBox.shrink();
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final phases = [for (final session in stale) reconnectPhase(session)];
    final waiting = phases
        .where(
          (phase) => phase == ReconnectPhase.ready || phase == ReconnectPhase.working || phase == ReconnectPhase.failed,
        )
        .length;
    final blockedCount = phases.where((phase) => phase == ReconnectPhase.held || phase == ReconnectPhase.failed).length;
    final reason = switch (staleReason(stale)) {
      StaleReason.version => '旧版本',
      StaleReason.config => '旧的设置',
      StaleReason.both => '旧版本或旧的设置',
    };
    final note = waiting > 0
        ? '重新连接后生效，对话继续；正在工作的会话在这一轮完成后重新连接'
        : phases.contains(ReconnectPhase.held)
        ? '后台仍有命令在运行的会话，需在该会话里点击「重新连接」'
        : phases.contains(ReconnectPhase.running)
        ? '正在重新连接…'
        : '已排定，这一轮完成后重新连接';
    final canOpen = widget.scope.controller.onOpenSession != null;
    final toggleLabel = _expanded
        ? '收起会话列表'
        : blockedCount > 0
        ? '查看 ${stale.length} 个会话（含 $blockedCount 个受阻）'
        : '查看 ${stale.length} 个会话';
    return Padding(
      padding: EdgeInsets.only(bottom: 16 * k),
      child: Semantics(
        container: true,
        liveRegion: true,
        explicitChildNodes: true,
        child: Container(
          padding: EdgeInsets.fromLTRB(setX * k, 10 * k, 12 * k, 10 * k),
          decoration: BoxDecoration(
            color: mix(c.brandSoft, 0.70, c.bg),
            border: Border.all(color: mix(c.brand, 0.28, c.border), width: k),
            borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8 * k,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 10 * k,
                children: [
                  Padding(
                    padding: EdgeInsets.only(top: 2 * k),
                    child: TapIconView(TapIcon.rotateCw, size: 15 * k, color: c.brand),
                  ),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: 2 * k,
                      children: [
                        Text(
                          '${stale.length} 个运行中的会话仍在使用$reason',
                          style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w600, color: c.fg),
                        ),
                        Text(note, style: TapText.sans(11.1429, height: 16.7143, color: c.fg2)),
                      ],
                    ),
                  ),
                  if (waiting > 0)
                    TapButton(
                      label: '重新连接',
                      small: true,
                      primary: true,
                      busy: _busy,
                      onPressed: _busy ? null : _reconnect,
                    ),
                ],
              ),
              if (_error case final err?) FormError('重新连接失败：$err'),
              Align(
                alignment: Alignment.centerLeft,
                child: TouchHitPad(
                  minHeight: 36,
                  child: TapTextButton(
                    label: toggleLabel,
                    icon: _expanded ? TapIcon.chevronUp : TapIcon.chevronDown,
                    iconSize: 13.5,
                    size: 11.1429,
                    onPressed: () => setState(() => _expanded = !_expanded),
                  ),
                ),
              ),
              if (_expanded)
                Container(
                  decoration: BoxDecoration(
                    color: c.bg,
                    border: Border.all(color: c.border, width: k),
                    borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(innerRadius(TapSizes.radiusMd * k, k)),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (final (index, session) in stale.indexed) ...[
                          if (index > 0) Container(height: k, color: c.border),
                          _StaleSessionRow(session: session, onTap: canOpen ? () => _openSession(session) : null),
                        ],
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _StaleSessionRow extends StatelessWidget {
  const _StaleSessionRow({required this.session, required this.onTap});

  final Session session;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final phase = reconnectPhase(session);
    final color = switch (phase) {
      ReconnectPhase.working || ReconnectPhase.pending || ReconnectPhase.running => c.brand,
      ReconnectPhase.held => mix(c.warning, 0.75, c.fg),
      ReconnectPhase.failed => c.destructive,
      _ => c.mutedFg,
    };
    final title = displayTitle(session);
    final state = reconnectStatus(session);
    final row = Padding(
      padding: EdgeInsets.symmetric(vertical: 8 * k, horizontal: 10 * k),
      child: Row(
        spacing: 8 * k,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 1 * k,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(12.0714, height: 17.5, weight: FontWeight.w500, color: c.fg),
                ),
                Text(
                  state,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(10.6786, height: 15.5, color: color),
                ),
              ],
            ),
          ),
          if (onTap != null) TapIconView(TapIcon.chevronRight, size: 14 * k, color: c.mutedFg),
        ],
      ),
    );
    if (onTap == null) return row;
    return FocusTap(
      onTap: onTap,
      unit: k,
      ring: RingStyle.inside,
      child: Semantics(
        container: true,
        button: true,
        label: '$title，$state',
        excludeSemantics: true,
        onTap: onTap,
        child: PressFill(onTap: onTap, radius: 0, child: row),
      ),
    );
  }
}
