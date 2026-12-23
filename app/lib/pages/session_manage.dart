// 「管理会话」：一個會話能改的、能做的都在這一頁（頂欄「⋯」的「管理会话…」打開；之後會話欄右鍵、详情的「配置」「权限
// 与设置」也打開這裡）。對應 web/src/SessionManage.tsx。目錄式：頂上是名稱與置頂，改了就存；「设置」一列一項、寫著現在
// 用的是什麼，點進去是那一項的一頁（配置、权限、项目里的设置文件）；「记录」是匯出、用量與恢復命令；隱藏、結束、刪除排
// 在最後、隔開，結束與刪除先確認。數字照網頁端手機版量的（app/tool/spec/pages.mjs 的 manage 情境）。
// 手機上每一層是推進來的一頁（左上角返回寫上一層的名稱、右上角「关闭」收起整疊，網頁端是同一個 Sheet 換內容）。
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../api/api.dart';
import '../api/models.dart';
import '../cli/pages.dart';
import '../logic/agent_files.dart';
import '../logic/agent_kinds.dart';
import '../logic/agent_profiles.dart';
import '../logic/export_chat.dart' show ExportMeta;
import '../logic/format.dart';
import '../logic/session_actions.dart' show resumeCommand;
import '../logic/session_list.dart';
import '../logic/session_manage.dart';
import '../logic/title.dart';
import '../logic/worktree.dart' show sessionWorkPath;
import '../state/config_doc.dart';
import '../state/session_ops.dart';
import '../state/session_settings.dart';
import '../state/session_usage.dart';
import '../state/workspace.dart';
import '../theme/color_mix.dart' show MixSpace;
import '../theme/theme.dart';
import '../ui/agent_icon.dart';
import '../ui/agent_pages.dart';
import '../ui/controls.dart';
import '../ui/form.dart' show cssPx;
import '../ui/glyph.dart';
import '../ui/icon.dart';
import '../ui/metric_cards.dart' show BentoCard, MetricPill, MetricTone;
import '../ui/option_menu.dart' show DangerButton;
import '../ui/press_fill.dart';
import '../ui/sheet.dart';
import '../ui/theme_part.dart';
import 'config_editor.dart';
import 'export_sheet.dart';
import 'session_pages.dart';
import 'session_directory.dart';
import 'session_usage_sheet.dart';
import '../ui/key_focus.dart';

/// 「管理会话」裡的幾頁（web/src/sessionManage.ts 的 ManagePage）：profile、permissions、files，「权限」底下各 CLI 自己的
/// 幾頁寫成 `permissions/<名稱>`。
const _titles = {'profile': '配置', 'permissions': '权限', 'files': '项目里的设置文件', 'directory': '更改工作目录'};

/// 打開「管理会话」。[activeId] 是正在看的會話（刪除時連同被它取代的舊紀錄一起刪，見 withLineage）；[onRemoved] 是刪除、
/// 隱藏了哪些會話（工作區不再保持掛載、正在看的離開它）；[onReplaced] 是重新連接、換配置現在就換好了（新的會話）；
/// [initial] 是直接打開哪一頁（详情的「配置」「权限与设置」）。
Future<void> showSessionManage(
  BuildContext context, {
  required Workspace workspace,
  required String sessionId,
  String? activeId,
  ValueChanged<Set<String>>? onRemoved,
  ValueChanged<Session>? onReplaced,
  String? initial,
}) async {
  final session = workspace.session(sessionId);
  final space = workspace.spaceOf(sessionId);
  if (session == null || space == null) return;
  final navigator = Navigator.of(context);
  final base = ModalRoute.of(context);
  final model = ManageModel(
    workspace: workspace,
    space: space,
    session: session,
    activeId: activeId,
    onRemoved: onRemoved,
    onReplaced: onReplaced,
    closeAll: () => navigator.popUntil((route) => route == base || route.isFirst),
  );
  if (initial != null) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final current = navigator.context;
      if (current.mounted) model.open(current, initial);
    });
  }
  await showSheet<void>(
    context,
    title: '管理会话',
    wide: true,
    builder: (context) => ManageOverview(model: model),
  );
  // 收起的動畫還在畫：等它畫完再收掉讀設定與用量的連線。
  Timer(const Duration(milliseconds: 400), model.dispose);
}

/// 這一疊頁面共用的：會話（重新連接、換配置之後跟著接替它的新會話）、會話等級的設定、用量、設定檔。
class ManageModel {
  ManageModel({
    required this.workspace,
    required this.space,
    required Session session,
    required this.closeAll,
    this.activeId,
    this.onRemoved,
    this.onReplaced,
  }) : _id = session.id,
       _last = session;

  final Workspace workspace;
  final ServerSpace space;
  final String? activeId;
  final ValueChanged<Set<String>>? onRemoved;
  final ValueChanged<Session>? onReplaced;

  /// 收起整疊（右上角的「关闭」、刪除之後）。
  final VoidCallback closeAll;
  final docs = DocCache();
  late final ops = SessionOps(workspace, onRemoved: onRemoved);
  final String _id;
  Session _last;
  final _settings = <String, SessionSettingsState>{};
  final _usage = <String, SessionUsageFeed>{};

  Api get api => space.api;

  /// 現在的會話：重新連接、換配置、恢復之後換成接替它的新會話（網頁端的 latestOf）；不在清單裡了（刪掉了）照最後看到的。
  Session get session => _last = latestOf(workspace.sessions, _id) ?? _last;

  String? get projectName => workspace.projects.where((project) => project.id == session.projectId).firstOrNull?.name;

  /// 會話等級的設定（讀不到對話紀錄的會話不讀）。
  SessionSettingsState settingsOf(Session session) => _settings.putIfAbsent(
    session.id,
    () => SessionSettingsState(api, session.id, enabled: hasTranscript(session.agent)),
  );

  /// 用量（讀得到對話紀錄的才有）。
  SessionUsageFeed? usageOf(Session session) =>
      hasTranscript(session.agent) ? _usage.putIfAbsent(session.id, () => SessionUsageFeed(space, session.id)) : null;

  String pageTitle(String page) {
    if (page.startsWith('permissions/')) {
      return rulesPagesOf(session.agent)?.subpages[page.substring('permissions/'.length)]?.title ?? '权限';
    }
    return _titles[page] ?? '管理会话';
  }

  /// 推進一頁（`permissions/<名稱>` 的上一層是「权限」，其他的是總覽）。
  void open(BuildContext context, String page) {
    final parent = page.startsWith('permissions/') ? 'permissions' : null;
    unawaited(
      showLevel<void>(
        context,
        title: pageTitle(page),
        back: parent == null ? '管理会话' : pageTitle(parent),
        onClose: closeAll,
        builder: (context) => ManageLevel(model: this, page: page),
      ),
    );
  }

  /// 打開一個專案裡的設定檔的原文；收起之後設定與每一頁讀的都重讀。
  Future<void> editFile(BuildContext context, AgentFile file) async {
    final session = this.session;
    final io = sessionFileIo(api, session.id, file.id);
    await showConfigEditor(context, file: file, load: io.load, save: io.save);
    unawaited(settingsOf(session).refresh());
    docs.reloadAll();
  }

  RulesProps rulesProps(BuildContext context, Session session) => RulesProps(
    api: api,
    session: session,
    state: settingsOf(session),
    open: (name) => open(context, 'permissions/$name'),
    onEditFile: (file) => unawaited(editFile(context, file)),
    docs: docs,
  );

  void dispose() {
    docs.dispose();
    for (final state in _settings.values) {
      state.dispose();
    }
    for (final feed in _usage.values) {
      feed.dispose();
    }
  }
}

/// 推進來的一頁：配置、项目里的设置文件、权限與它底下的幾頁。
class ManageLevel extends StatelessWidget {
  const ManageLevel({super.key, required this.model, required this.page});

  final ManageModel model;
  final String page;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: model.workspace,
    builder: (context, _) {
      final session = model.session;
      final rules = rulesPagesOf(session.agent);
      final sub = page.startsWith('permissions/') ? page.substring('permissions/'.length) : null;
      if (page == 'directory') {
        return SessionDirectoryPage(
          space: model.space,
          session: session,
          onChanged: (next, pending, path) {
            if (next != null) {
              // 先讓工作區標記本機發起的接替，再加入清單，草稿與提示才能依原有流程交接。
              final replaced = model.onReplaced;
              if (replaced != null) {
                replaced(next);
              } else {
                model.space.addSession(next);
              }
            }
            if (!pending) model.closeAll();
          },
        );
      }
      if (page == 'profile') {
        return DocScroll(
          top: 14,
          children: [_ProfilePage(model: model, session: session)],
        );
      }
      if (page == 'files') {
        return DocScroll(
          top: 18,
          children: [
            FilesPage(
              api: model.api,
              session: session,
              state: model.settingsOf(session),
              agents: model.space.agents,
              onEdit: (file) => unawaited(model.editFile(context, file)),
              onReplaced: model.onReplaced,
            ),
          ],
        );
      }
      if (rules == null) return const SizedBox();
      final props = model.rulesProps(context, session);
      if (sub != null) {
        final render = rules.subpages[sub]?.render;
        return DocScroll(top: 14, children: [if (render != null) render(props)]);
      }
      return DocScroll(top: 18, children: [rules.page(props)]);
    },
  );
}

/// 總覽：名稱與置頂、設定、記錄，最後是隱藏、結束、刪除。
class ManageOverview extends StatefulWidget {
  const ManageOverview({super.key, required this.model});

  final ManageModel model;

  @override
  State<ManageOverview> createState() => _ManageOverviewState();
}

/// 頂上一行寫的：正在存、已保存（名稱可以撤銷）、存不進去的原因。
typedef _Saved = ({SaveState state, String text, VoidCallback? undo, int at});

class _ManageOverviewState extends State<ManageOverview> {
  _Saved? _saved;

  /// 置頂各裝置共用：開關先照你按的顯示，清單由工作區事件更新。
  bool? _pinned;
  int? _pinnedAt;
  var _copied = false;
  Timer? _copiedTimer;
  Timer? _savedTimer;
  Timer? _clock;

  ManageModel get model => widget.model;

  @override
  void initState() {
    super.initState();
    // 頂上那一行的狀態跟著時間變（「空闲」之後的幾分鐘、輸出中）：30 秒重畫一次（網頁端的 useNow(30_000)）。
    _clock = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _copiedTimer?.cancel();
    _savedTimer?.cancel();
    _clock?.cancel();
    super.dispose();
  }

  Future<void> _save(String text, Future<void> Function() run, [VoidCallback? undo]) async {
    setState(() => _saved = (state: SaveState.saving, text: '正在保存…', undo: null, at: _now()));
    try {
      await run();
      if (!mounted) return;
      setState(() => _saved = (state: SaveState.ok, text: text, undo: undo, at: _now()));
      _savedTimer?.cancel();
      _savedTimer = Timer(const Duration(milliseconds: 6000), () {
        if (mounted) setState(() {});
      });
    } on Object catch (failure) {
      if (!mounted) return;
      final message = failure is ApiError ? failure.message : '$failure';
      setState(
        () => _saved = (state: SaveState.error, text: message.isEmpty ? '保存失败' : message, undo: null, at: _now()),
      );
    }
  }

  int _now() => DateTime.now().millisecondsSinceEpoch;

  /// 名稱改了就存：存好可以撤銷（寫回原本的名稱）。
  void _rename(Session session, String? name) {
    final before = (session.name?.trim() ?? '').isEmpty ? null : session.name!.trim();
    unawaited(
      _save(
        name != null ? '已保存名称' : '已恢复为 CLI 的标题',
        () => model.ops.rename(session, name),
        () => unawaited(_save('已撤销', () => model.ops.rename(session, before))),
      ),
    );
  }

  void _pin(Session session, bool checked) {
    setState(() => _pinned = checked);
    unawaited(
      _save(checked ? '已置顶' : '已取消置顶', () async {
        try {
          await model.ops.pin(session, checked);
        } catch (_) {
          if (mounted) setState(() => _pinned = null);
          rethrow;
        }
      }),
    );
  }

  Future<void> _copy(String command) async {
    await Clipboard.setData(ClipboardData(text: command));
    if (!mounted) return;
    setState(() => _copied = true);
    _copiedTimer?.cancel();
    _copiedTimer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: model.workspace,
    builder: (context, _) {
      final session = model.session;
      // 別處改了置頂（清單送來新的時間）：開關照清單。
      if (session.pinnedAt != _pinnedAt) {
        _pinnedAt = session.pinnedAt;
        _pinned = null;
      }
      final settings = model.settingsOf(session);
      final usage = model.usageOf(session);
      return ListenableBuilder(
        listenable: Listenable.merge([settings, ?usage]),
        builder: (context, _) => _overview(context, session, settings, usage),
      );
    },
  );

  Widget _overview(BuildContext context, Session session, SessionSettingsState settings, SessionUsageFeed? usage) {
    final k = cssPx(context);
    final now = DateTime.now().millisecondsSinceEpoch;
    final known = hasTranscript(session.agent);
    final agents = model.space.agents;
    final agent = agents.where((item) => item['id'] == session.agent).firstOrNull;
    final profiles = agentProfiles(agent);
    final profile = pickProfile(agent, session.profile);
    final switchable = profiles.length > 1 && session.running && resumes(session.agent);
    final data = settings.data;
    final rules = rulesPagesOf(session.agent);
    final command = resumeCommand(session);
    final custom = (session.name?.trim() ?? '').isNotEmpty;
    final cli = cliTitle(session);
    final pinned = _pinned ?? session.pinnedAt != null;
    final title = displayTitle(session);
    final name = agentNameOf(session.agent, agents);
    final project = model.projectName;
    final reconnect = session.reconnect;
    final pendingDirectory = reconnect != null && (reconnect.pending || reconnect.running) ? reconnect.directory : null;
    final status = headStatus(session, now);
    final saved = _saved;
    final shown = saved != null && (saved.state != SaveState.ok || now - saved.at < 6000) ? saved : null;
    final usageText = usage == null ? '' : usageSummary(usage.report);
    return DocScroll(
      top: 12,
      children: [
        _Lead(session: session, status: status, project: project, agentName: name),
        SizedBox(height: 10 * k),
        StatusLine(
          state: shown?.state ?? SaveState.idle,
          text: shown?.text ?? '更改自动保存',
          onUndo: shown?.state == SaveState.ok ? shown?.undo : null,
        ),
        SizedBox(height: 8 * k),
        SettingsSection(
          children: [
            _NameRow(
              value: custom ? session.name!.trim() : cli,
              cli: cli,
              custom: custom,
              onCommit: (text) {
                final change = nameChange(text, session);
                if (!change.unchanged) _rename(session, change.name);
              },
              onReset: () => _rename(session, null),
            ),
            SettingSwitch(
              title: '置顶',
              note: '列在会话栏最上面，电脑和手机都一样',
              value: pinned,
              onChanged: (checked) => _pin(session, checked),
            ),
          ],
        ),
        SizedBox(height: 20 * k),
        SettingsSection(
          title: '工作目录',
          icon: TapIcon.folder,
          note: pendingDirectory == null ? null : '已排定：$pendingDirectory',
          children: [
            Entry(
              icon: TapIcon.folderOpen,
              label: '工作目录',
              value:
                  sessionWorkPath(
                    session.worktree,
                    model.space.projects.where((item) => item.id == session.projectId).firstOrNull?.path,
                    session.directory,
                  ) ??
                  '尚未读取',
              mono: true,
              anywhere: true,
              onTap: () => model.open(context, 'directory'),
            ),
          ],
        ),
        if (known) ...[
          SizedBox(height: 20 * k),
          SettingsSection(
            title: '设置',
            icon: TapIcon.slidersHorizontal,
            children: [
              if (profiles.isNotEmpty)
                Entry(
                  icon: TapIcon.layers,
                  label: '配置',
                  value: profile?.name ?? '默认',
                  pill: MetricTone.neutral,
                  onTap: switchable ? () => model.open(context, 'profile') : null,
                ),
              if (rules != null)
                rules.entry(model.rulesProps(context, session), () => model.open(context, 'permissions')),
              Entry(
                icon: TapIcon.fileCode,
                label: '项目里的设置文件',
                anywhere: true,
                value: data != null ? filesSummary(data.files) : settings.error ?? '正在读取…',
                warn: settings.error != null,
                onTap: () => model.open(context, 'files'),
              ),
            ],
          ),
          SizedBox(height: 20 * k),
          SettingsSection(
            title: '记录',
            icon: TapIcon.activity,
            children: [
              Entry(
                icon: TapIcon.download,
                label: '导出对话',
                value: 'Markdown、HTML 或图片',
                onTap: () => unawaited(
                  showExportSheet(
                    context,
                    space: model.space,
                    sessionId: session.id,
                    meta: () => ExportMeta(title: title, agent: name, project: project, exportedAt: _now()),
                  ),
                ),
              ),
              if (usage != null)
                Entry(
                  icon: TapIcon.chartColumn,
                  label: '用量',
                  value: usageText.isNotEmpty ? usageText : '尚无',
                  pill: usageText.isNotEmpty ? MetricTone.brand : MetricTone.neutral,
                  onTap: () => unawaited(
                    showSessionUsageSheet(
                      context,
                      space: model.space,
                      sessionId: session.id,
                      title: title,
                      feed: usage,
                    ),
                  ),
                ),
              if (command != null) _CopyRow(command: command, copied: _copied, onTap: () => unawaited(_copy(command))),
            ],
          ),
        ],
        SizedBox(height: 20 * k),
        _EndRows(
          model: model,
          session: session,
          batch: model.space.capabilities['batch'] == true,
          onDeleted: model.closeAll,
        ),
      ],
    );
  }
}

/// 頂部 Bento 狀態頭卡：38 見方 CLI 圖示框（`c.bg`＋細框）、粗體會話標題與狀態／專案／CLI 微膠囊列。
class _Lead extends StatelessWidget {
  const _Lead({required this.session, required this.status, required this.project, required this.agentName});

  final Session session;
  final ({SessionState glyph, String text, HeadTone tone}) status;
  final String? project;
  final String agentName;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    Color lab(Color a, double share, Color b) => mix(a, share, b, space: MixSpace.oklab);
    final (statusBg, statusFg) = switch (status.tone) {
      HeadTone.attention => (lab(c.warning, dark ? 0.20 : 0.13, c.surface), lab(c.warning, dark ? 0.85 : 0.72, c.fg)),
      HeadTone.ended => (c.muted, c.mutedFg),
      _ => (lab(c.brand, dark ? 0.18 : 0.11, c.surface), lab(c.brand, dark ? 0.85 : 0.82, c.fg)),
    };
    return BentoCard(
      padding: EdgeInsets.all(14 * k),
      child: Row(
        spacing: 12 * k,
        children: [
          Container(
            width: 38 * k,
            height: 38 * k,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: c.bg,
              border: Border.all(color: c.border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            ),
            child: AgentIcon(session.agent, size: 20 * k),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 5 * k,
              children: [
                Semantics(
                  header: true,
                  child: Text(
                    displayTitle(session),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(13.9286, height: 20.0, weight: FontWeight.w600, color: c.fg),
                  ),
                ),
                Wrap(
                  spacing: 6 * k,
                  runSpacing: 4 * k,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Container(
                      padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: 2 * k),
                      decoration: BoxDecoration(
                        color: statusBg,
                        borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 5 * k,
                        children: [
                          Semantics(
                            label: stateLabels[status.glyph],
                            child: StateGlyph(GlyphState.values.byName(status.glyph.name)),
                          ),
                          Text(
                            status.text,
                            style: TapText.sans(10.6786, height: 15.0, weight: FontWeight.w500, color: statusFg),
                          ),
                        ],
                      ),
                    ),
                    if ((project ?? '').isNotEmpty) MetricPill(text: project!, icon: TapIcon.folder, compact: true),
                    if (agentName.isNotEmpty) MetricPill(text: agentName, compact: true),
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

/// 名稱（`.setting-row.manage-name`）：左邊「名称」（往下 8，對齊輸入框的字），右邊輸入框（改了離開輸入框或按回車就存）；
/// 有自己取的名稱時下面寫 CLI 的標題與「改回」。
class _NameRow extends StatelessWidget {
  const _NameRow({
    required this.value,
    required this.cli,
    required this.custom,
    required this.onCommit,
    required this.onReset,
  });

  final String value;
  final String cli;
  final bool custom;
  final ValueChanged<String> onCommit;
  final VoidCallback onReset;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Padding(
      padding: EdgeInsets.symmetric(vertical: 8 * k, horizontal: setX * k),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 16 * k,
        children: [
          Padding(
            padding: EdgeInsets.only(top: 8 * k),
            child: ExcludeSemantics(
              child: Text('名称', style: TapText.sans(13, height: 19.5, color: c.fg)),
            ),
          ),
          Expanded(
            // `.setting-row` 是 space-between：輸入框寬到 26em 為止，再寬的地方（電腦的對話框）輸入框貼著右邊。
            child: Align(
              alignment: Alignment.topRight,
              child: ConstrainedBox(
                // `max-width: 26em`：跟著字級（觸控 13、電腦 14），不是固定的像素，不乘 cssPx（電腦上 364）。
                constraints: const BoxConstraints(maxWidth: 26 * 13),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 4 * k,
                  children: [
                    AutoText(
                      label: '会话名称',
                      value: value,
                      placeholder: cli,
                      mono: false,
                      maxLength: 100,
                      onCommit: onCommit,
                    ),
                    if (custom)
                      Wrap(
                        spacing: 8 * k,
                        runSpacing: 2 * k,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text('CLI 的标题是「$cli」', style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg)),
                          Semantics(
                            container: true,
                            button: true,
                            label: '改回',
                            onTap: onReset,
                            excludeSemantics: true,
                            // `.text-button`：按著時品牌色薄染的底（`.text-button:active`）。
                            child: PressFill(
                              onTap: onReset,
                              child: Text(
                                '改回',
                                style: TapText.sans(11.1429, height: 16.7143, weight: FontWeight.w500, color: c.brand),
                              ),
                            ),
                          ),
                        ],
                      ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 恢復命令（`.manage-copy`）：左側小圖示配標題、等寬命令與右側微膠囊操作鈕，複製後 1.6 秒顯示「已复制」。
class _CopyRow extends StatelessWidget {
  const _CopyRow({required this.command, required this.copied, required this.onTap});

  final String command;
  final bool copied;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Semantics(
      container: true,
      button: true,
      label: '恢复命令',
      value: command,
      hint: copied ? '已复制' : '复制',
      onTap: onTap,
      excludeSemantics: true,
      child: DocPressable(
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: 48 * 13 / 14),
          padding: EdgeInsets.symmetric(vertical: 8 * k, horizontal: setX * k),
          child: Row(
            spacing: 12 * k,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 8 * k,
                children: [
                  TapIconView(TapIcon.squareTerminal, size: 14.5 * k, color: c.mutedFg),
                  Text('恢复命令', style: TapText.sans(13, height: 19.5, color: c.fg)),
                ],
              ),
              Expanded(
                child: Text(
                  command,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.right,
                  style: TapText.mono(11.1429, height: 16.1571, color: c.mutedFg),
                ),
              ),
              MetricPill(
                text: copied ? '已复制' : '复制',
                icon: copied ? TapIcon.check : TapIcon.copy,
                tone: copied ? MetricTone.success : MetricTone.brand,
                compact: true,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

enum _EndAction { hide, unhide, end, delete }

/// 最後隔開的幾列：隱藏（取消隱藏）、結束、刪除。隱藏執行中的會話會先結束進程，跟結束、刪除一樣先確認；刪除連同被它
/// 取代的舊紀錄一起刪，舊的才不會又冒出來。
class _EndRows extends StatefulWidget {
  const _EndRows({required this.model, required this.session, required this.batch, required this.onDeleted});

  final ManageModel model;
  final Session session;

  /// 後端能隱藏會話、一次處理多個會話。
  final bool batch;
  final VoidCallback onDeleted;

  @override
  State<_EndRows> createState() => _EndRowsState();
}

class _EndRowsState extends State<_EndRows> {
  _EndAction? _confirming;
  _EndAction? _busy;
  String? _error;

  Session get _session => widget.session;

  ({String text, String action})? _ask(_EndAction action) {
    final running = _session.running;
    final title = displayTitle(_session);
    return switch (action) {
      _EndAction.hide => running ? (text: '结束并隐藏「$title」？CLI 进程会立即终止；可以在「已隐藏」里找回，也能从历史对话接着做。', action: '结束并隐藏') : null,
      _EndAction.unhide => null,
      _EndAction.end => (text: '结束 CLI 进程？进程会立即终止，保留的输出仍可查看。', action: '结束进程'),
      _EndAction.delete => (
        text:
            '删除「$title」？${running ? '会先结束 CLI 进程；' : ''}只删 Tap-Code 里的这条会话和输出回放，CLI 自己的对话记录不受影响，之后仍可从历史对话恢复。${worktreeDeleteNote(_session)}',
        action: running ? '结束并删除' : '删除',
      ),
    };
  }

  Future<void> _run(_EndAction action) async {
    setState(() {
      _busy = action;
      _error = null;
    });
    final ops = widget.model.ops;
    try {
      if (action == _EndAction.end) {
        await ops.terminate(_session);
      } else if (action == _EndAction.delete && !widget.batch) {
        await ops.remove(_session);
      } else {
        final batchAction = switch (action) {
          _EndAction.hide => BatchAction.hide,
          _EndAction.unhide => BatchAction.unhide,
          _ => BatchAction.delete,
        };
        final ids = action == _EndAction.delete
            ? withLineage(widget.model.workspace.sessions, widget.model.activeId, [_session.id])
            : [_session.id];
        final result = await ops.batch(batchAction, ids);
        final failed = failureText(
          batchAction,
          BatchResult(
            done: result.done,
            failed: [
              for (final item in result.failed)
                if (item.id == _session.id) item,
            ],
          ),
        );
        if (failed.isNotEmpty) throw ApiError(failed, 0);
      }
      if (!mounted) return;
      setState(() {
        _busy = null;
        _confirming = null;
      });
      if (action == _EndAction.delete) widget.onDeleted();
    } on Object catch (failure) {
      if (mounted) {
        setState(() {
          _busy = null;
          _error = failure is ApiError ? failure.message : '$failure';
        });
      }
    }
  }

  void _start(_EndAction action) {
    setState(() => _error = null);
    if (_ask(action) != null) {
      setState(() => _confirming = action);
    } else {
      unawaited(_run(action));
    }
  }

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final confirming = _confirming;
    final confirm = confirming == null ? null : _ask(confirming);
    final running = _session.running;
    final busy = _busy != null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (confirm != null)
          _Confirm(
            text: confirm.text,
            action: confirm.action,
            icon: confirming == _EndAction.delete ? TapIcon.trash2 : TapIcon.power,
            busy: busy,
            armKey: confirming!,
            onCancel: () => setState(() => _confirming = null),
            onRun: () => unawaited(_run(confirming)),
          )
        else
          SettingsCard(
            children: [
              if (widget.batch)
                _session.hiddenAt != null
                    ? _EndRow(
                        icon: TapIcon.eye,
                        title: '取消隐藏',
                        note: '回到会话栏原来的项目文件夹',
                        busy: _busy == _EndAction.unhide,
                        enabled: !busy,
                        onTap: () => _start(_EndAction.unhide),
                      )
                    : _EndRow(
                        icon: TapIcon.eyeOff,
                        title: running ? '结束并隐藏' : '隐藏',
                        note: '不在会话栏、搜索和提醒里显示，可以在「已隐藏」里找回',
                        busy: _busy == _EndAction.hide,
                        enabled: !busy,
                        onTap: () => _start(_EndAction.hide),
                      ),
              if (running)
                _EndRow(
                  icon: TapIcon.power,
                  title: '结束会话',
                  note: 'CLI 进程会立即终止，保留的输出仍可查看',
                  danger: true,
                  busy: _busy == _EndAction.end,
                  enabled: !busy,
                  onTap: () => _start(_EndAction.end),
                ),
              _EndRow(
                icon: TapIcon.trash2,
                title: '删除会话',
                note: '只删 Tap-Code 里的记录，CLI 自己的对话记录还在',
                danger: true,
                busy: _busy == _EndAction.delete,
                enabled: !busy,
                onTap: () => _start(_EndAction.delete),
              ),
            ],
          ),
        if (_error != null)
          Padding(padding: EdgeInsets.fromLTRB((setX + 1) * k, 8 * k, (setX + 1) * k, 0), child: FormError(_error!)),
      ],
    );
  }
}

/// 最後幾列的一列（`.setting-row.manage-end-row`）：16 的圖示（--fg-2，危險的是紅的）、名稱與說明；至少 52 高。
class _EndRow extends StatelessWidget {
  const _EndRow({
    required this.icon,
    required this.title,
    required this.note,
    required this.busy,
    required this.enabled,
    required this.onTap,
    this.danger = false,
  });

  final TapIcon icon;
  final String title;
  final String note;
  final bool danger;
  final bool busy;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    final color = danger ? c.destructive : c.fg;
    final badgeBg = danger ? mix(c.destructive, dark ? 0.18 : 0.10, c.surface, space: MixSpace.oklab) : c.bg;
    final badgeBorder = danger ? mix(c.destructive, dark ? 0.34 : 0.24, c.border, space: MixSpace.oklab) : c.border;
    return Semantics(
      container: true,
      button: true,
      enabled: enabled,
      label: title,
      hint: note,
      onTap: enabled ? onTap : null,
      excludeSemantics: true,
      child: Opacity(
        opacity: busy ? 0.6 : 1,
        child: DocPressable(
          enabled: enabled,
          onTap: onTap,
          child: Container(
            constraints: BoxConstraints(minHeight: 52 * k),
            padding: EdgeInsets.symmetric(vertical: 8 * k, horizontal: setX * k),
            child: Row(
              spacing: 12 * k,
              children: [
                Container(
                  width: 28 * k,
                  height: 28 * k,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: badgeBg,
                    border: Border.all(color: badgeBorder, width: k),
                    borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                  ),
                  child: busy
                      ? Spinner(size: 14.5 * k, color: danger ? c.destructive : c.fg2)
                      : TapIconView(icon, size: 14.5 * k, color: danger ? c.destructive : c.fg2),
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: TapText.sans(13, height: 19.5, weight: FontWeight.w500, color: color),
                      ),
                      Padding(
                        padding: EdgeInsets.only(top: 2 * k),
                        child: Text(note, style: TapText.sans(11.1429, height: 17.2714, color: c.mutedFg)),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 確認（`.manage-confirm`）：柔和危險色 Bento 卡片、留白 14、說明（13×縮放、行高 1.6），底下靠右「取消」與確認鍵。
class _Confirm extends StatelessWidget {
  const _Confirm({
    required this.text,
    required this.action,
    required this.icon,
    required this.busy,
    required this.armKey,
    required this.onCancel,
    required this.onRun,
  });

  final String text;
  final String action;
  final TapIcon icon;
  final bool busy;
  final Object armKey;
  final VoidCallback onCancel;
  final VoidCallback onRun;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.all(setX * k),
      decoration: BoxDecoration(
        color: mix(c.destructive, dark ? 0.14 : 0.06, c.surface, space: MixSpace.oklab),
        border: Border.all(
          color: mix(c.destructive, dark ? 0.36 : 0.26, c.border, space: MixSpace.oklab),
          width: k,
        ),
        borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10 * k,
        children: [
          Text(text, style: TapText.sans(12.0714, height: 19.3143, color: c.fg2)),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            spacing: 8 * k,
            children: [
              TapButton(label: '取消', onPressed: busy ? null : onCancel),
              ArmedDanger(label: action, icon: icon, busy: busy, armKey: armKey, onPressed: busy ? null : onRun),
            ],
          ),
        ],
      ),
    );
  }
}

/// 紅色的確認鍵（`.button.is-danger` 加 ArmedButton）：42 高、左右 14、圓角 8，前面 15 的圖示；出現（或換成另一項的確認）
/// 0.6 秒後才按得下，之前淡到 0.4，免得連點兩下就確認了。小一號的照 [DangerButton]。
class ArmedDanger extends StatefulWidget {
  const ArmedDanger({
    super.key,
    required this.label,
    required this.armKey,
    required this.onPressed,
    this.icon,
    this.busy = false,
  });

  final String label;
  final TapIcon? icon;
  final bool busy;
  final Object armKey;
  final VoidCallback? onPressed;

  @override
  State<ArmedDanger> createState() => _ArmedDangerState();
}

class _ArmedDangerState extends State<ArmedDanger> {
  Timer? _timer;
  Object? _armedFor;
  var _down = false;

  bool get _armed => _armedFor != null && _armedFor == widget.armKey;

  @override
  void initState() {
    super.initState();
    _arm();
  }

  @override
  void didUpdateWidget(ArmedDanger old) {
    super.didUpdateWidget(old);
    if (old.armKey != widget.armKey) _arm();
  }

  void _arm() {
    _timer?.cancel();
    final key = widget.armKey;
    _timer = Timer(const Duration(milliseconds: 600), () {
      if (mounted) setState(() => _armedFor = key);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    const white = Color(0xffffffff);
    final enabled = _armed && widget.onPressed != null;
    final background = _down ? mix(c.destructiveFill, 0.86, c.bg) : c.destructiveFill;
    return FocusTap(
      onTap: enabled ? widget.onPressed : null,
      radius: TapSizes.radiusSm * k,
      unit: k,
      onPress: (down) => setState(() => _down = down),
      child: Semantics(
        container: true,
        button: true,
        enabled: enabled,
        label: widget.label,
        onTap: enabled ? widget.onPressed : null,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: enabled ? (_) => setState(() => _down = true) : null,
          onTapUp: (_) => setState(() => _down = false),
          onTapCancel: () => setState(() => _down = false),
          onTap: enabled ? widget.onPressed : null,
          child: AnimatedOpacity(
            duration: TapMotion.normal,
            opacity: _armed ? (widget.busy ? 0.8 : 1) : 0.4,
            // 主題的掛勾樣式（`.button.is-danger`）。
            child: PartButton(
              variants: const {'danger-fill'},
              disabled: !enabled,
              active: _down,
              box: BoxDecoration(color: background, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
              foreground: white,
              scale: k,
              builder: (context, decoration, part, ink) => Container(
                height: 42 * k,
                padding: EdgeInsets.symmetric(horizontal: 14 * k),
                decoration: decoration,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 7 * k,
                  children: [
                    if (widget.busy)
                      Spinner(size: 15 * k, color: ink)
                    else if (widget.icon != null)
                      TapIconView(widget.icon!, size: 15 * k, color: ink),
                    Text(
                      PartText.text(part, TapType.buttonCase.apply(widget.label)),
                      style: PartText.style(
                        part,
                        TapText.sans(
                          12.5357,
                          height: 18.8036,
                          weight: TapType.button,
                          letterSpacing: noSpacing,
                          color: ink,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 「配置」：這個會話用設定 → Agent 的哪一組配置，選了就換。設定一樣的只換名字，不一樣的跟改了設定一樣重新連接（空著的
/// 現在換，工作中的做完這一輪再換，對話接著）。
class _ProfilePage extends StatefulWidget {
  const _ProfilePage({required this.model, required this.session});

  final ManageModel model;
  final Session session;

  @override
  State<_ProfilePage> createState() => _ProfilePageState();
}

class _ProfilePageState extends State<_ProfilePage> {
  var _busy = false;
  String? _error;
  var _note = '';

  Future<void> _change(String profile) async {
    setState(() {
      _busy = true;
      _error = null;
      _note = '';
    });
    try {
      final result = await widget.model.api.post<Map<String, dynamic>>(
        '/sessions/${Uri.encodeComponent(widget.session.id)}/profile',
        {'profile': profile},
      );
      final next = result['session'];
      if (next is Map) widget.model.onReplaced?.call(Session.fromJson(next.cast<String, dynamic>()));
      if (!mounted) return;
      setState(
        () => _note = next is Map
            ? '已经用这一组重新连接'
            : result['pending'] == true
            ? '做完这一轮就用这一组重新连接'
            : '已经换成这一组（设置一样，不用重新连接）',
      );
    } on ApiError catch (failure) {
      if (mounted) setState(() => _error = failure.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final session = widget.session;
    final agents = widget.model.space.agents;
    final agent = agents.where((item) => item['id'] == session.agent).firstOrNull;
    final list = agentProfiles(agent);
    final current = pickProfile(agent, session.profile);
    final switchable = session.running && resumes(session.agent);
    final status = _busy
        ? const StatusLine(state: SaveState.saving, text: '正在换…')
        : _error != null
        ? StatusLine(state: SaveState.error, text: _error!)
        : _note.isNotEmpty
        ? StatusLine(state: SaveState.ok, text: _note)
        : StatusLine(state: SaveState.idle, text: switchable ? '选择后立即切换' : '会话已结束，无法切换');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 12 * k,
      children: [
        status,
        Semantics(
          label: '配置',
          explicitChildNodes: true,
          child: SettingsCard(
            children: [
              for (final item in list)
                _Choice(
                  name: item.name,
                  note: profileParts(session.agent, item).isEmpty
                      ? '跟随 CLI 自己的设置'
                      : profileParts(session.agent, item).join(' · '),
                  on: item.id == current?.id,
                  enabled: switchable && !_busy,
                  onTap: () {
                    setState(() => _note = '');
                    if (item.id != current?.id) unawaited(_change(item.id));
                  },
                ),
            ],
          ),
        ),
        Transform.translate(
          offset: Offset(0, -2 * k),
          child: DocNote(
            '设置不一样的会重新连接：空着的马上换，正在工作的做完这一轮再换，对话接着。每一组的内容在 设置 → Agent → ${agentNameOf(session.agent, agents)} → 多组配置 里改。',
          ),
        ),
      ],
    );
  }
}

/// 一組配置（`.setting-row.manage-choice`）：名稱與摘要，選中的右邊一個品牌色的勾；按不下的（不是選中的）淡到 0.6。
class _Choice extends StatelessWidget {
  const _Choice({required this.name, required this.note, required this.on, required this.enabled, required this.onTap});

  final String name;
  final String note;
  final bool on;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Semantics(
      container: true,
      inMutuallyExclusiveGroup: true,
      checked: on,
      enabled: enabled,
      label: name,
      hint: note,
      onTap: enabled ? onTap : null,
      excludeSemantics: true,
      child: Opacity(
        opacity: !enabled && !on ? 0.6 : 1,
        child: DocPressable(
          enabled: enabled,
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: 48 * 13 / 14),
            padding: EdgeInsets.symmetric(vertical: 8 * k, horizontal: setX * k),
            child: Row(
              spacing: 16 * k,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(name, style: TapText.sans(13, height: 19.5, color: c.fg)),
                      Padding(
                        padding: EdgeInsets.only(top: 2 * k),
                        child: Text(note, style: TapText.sans(11.1429, height: 17.2714, color: c.mutedFg)),
                      ),
                    ],
                  ),
                ),
                if (on) TapIconView(TapIcon.check, size: 16 * k, stroke: 2, color: c.brand),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
