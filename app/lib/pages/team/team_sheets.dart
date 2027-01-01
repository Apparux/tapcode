// 團隊的面板：團隊設定與歸檔、添加成員、專案檔案。團隊模式的統籌會話頁與舊的
// 團隊頁共用。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../cli/index.dart' show StartOptions, cliOf, startDefaults;
import '../../logic/inspector.dart' show InspectorTab, InspectorView;
import '../../logic/settings_nav.dart' show agentLabel;
import '../../logic/team.dart';
import '../../logic/team_member_detail.dart' show teamMemberNameError;
import '../../logic/team_rules.dart' show teamRulesSummary;
import '../../state/teams.dart';
import '../../state/workspace.dart';
import '../../theme/theme.dart';
import '../../ui/agent_pages.dart' show Entry;
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/ui_scale.dart';
import '../../ui/view_prefs.dart';
import '../session/addon_field.dart' show FieldAddons, fieldAddonsFor;
import '../session/files_panel.dart';
import '../settings/parts.dart' show ArmedDangerButton, SettingSwitch, SettingsSection;
import 'team_role_prompt.dart';
import 'team_rules.dart' show openTeamRules;
import 'team_member_options.dart';
import 'team_tap.dart';
import 'team_watchdog.dart';

/// 團隊設定與歸檔（頂欄的「团队设置」）：改名、worktree 隔離、空閒休眠、成員完成後通知統籌，歸檔。保存、
/// 歸檔有忙碌狀態，連點不會送兩次；名稱空白時提示「请输入名称」；沒做成的原因寫在面板裡。內容可以捲動，鍵盤打開時整塊
/// 讓出鍵盤的高，下面的欄位與「保存更改」不被遮住。「结束全部会话并归档」先展開確認（照實列出
/// 會結束的會話與會刪的分支），確認鍵剛出現的 0.6 秒按不下（ArmedDangerButton）。
class TeamManageSheet extends StatefulWidget {
  const TeamManageSheet({super.key, required this.controller, required this.summary, required this.onArchived});

  final TeamController controller;
  final TeamSummary summary;

  /// 歸檔好了：結束會話、清理 worktree 的結果。
  final ValueChanged<TeamArchiveReport> onArchived;

  @override
  State<TeamManageSheet> createState() => _ManageSheetState();
}

class _ManageSheetState extends State<TeamManageSheet> {
  late final _name = TextEditingController(text: widget.summary.name);
  final _nameFocus = FocusNode();
  late var _autoWorktree = widget.summary.autoWorktree;
  late var _idleSleepMinutes = widget.summary.idleSleepMinutes;
  late var _notifyLeader = widget.summary.notifyLeader;
  late var _watchdogProfile = widget.summary.watchdogProfile;
  var _cleanupMerged = true;

  /// 按下的是哪一個歸檔（`archive`、`terminate`）：那一顆轉圈。
  String? _archiving;
  String? _error;

  /// 「结束全部会话并归档」的確認展開著。
  var _confirming = false;
  final _confirmBox = GlobalKey();

  /// 展開確認：先讀最新的分支狀態（確認裡列出會刪哪些分支），確認框捲到看得見。
  void _askTerminate() {
    setState(() {
      _error = null;
      _confirming = true;
    });
    if (_cleanupMerged) unawaited(widget.controller.loadChanges());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final box = _confirmBox.currentContext;
      if (box == null || !box.mounted) return;
      Scrollable.ensureVisible(
        box,
        duration: TapMotion.normal,
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
      );
    });
  }

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_changed);
    // 側欄團隊選單開的控制器不自動讀取：讀一次團隊，才知道執行內核有沒有團隊規則（入口照它顯示）。讀取會通知監聽者，
    // 等這一格畫完再讀，不在建構途中改狀態。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final controller = widget.controller;
      if (mounted && !controller.rulesKnown && !controller.loading) unawaited(controller.refresh());
    });
  }

  @override
  void dispose() {
    widget.controller.removeListener(_changed);
    _name.dispose();
    _nameFocus.dispose();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  bool get _busy => widget.controller.saving || widget.controller.archiving;

  Future<void> _save() async {
    final name = _name.text.trim();
    if (name.isEmpty) {
      setState(() => _error = '请输入名称');
      return;
    }
    final canWatchdog = teamWatchdogSupported(widget.controller.space.capabilities);
    setState(() => _error = null);
    try {
      final saved = await widget.controller.updateSettings(
        name: name,
        autoWorktree: _autoWorktree,
        idleSleepMinutes: _idleSleepMinutes,
        notifyLeader: _notifyLeader,
        watchdogProfile: canWatchdog ? _watchdogProfile : null,
      );
      if (saved && mounted) Navigator.of(context).pop();
    } catch (failure) {
      if (mounted) setState(() => _error = teamFailure(failure, '保存'));
    }
  }

  Future<void> _archive({required bool terminate}) async {
    setState(() {
      _error = null;
      _archiving = terminate ? 'terminate' : 'archive';
    });
    try {
      final report = await widget.controller.archive(
        terminateSessions: terminate,
        cleanupMergedWorktrees: _cleanupMerged,
      );
      if (report != null) widget.onArchived(report);
    } catch (failure) {
      if (mounted) setState(() => _error = teamFailure(failure, '归档'));
    } finally {
      if (mounted) setState(() => _archiving = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final mobile = UiScale.mobileOf(context);
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final saving = widget.controller.saving;
    final content = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 14 * k,
      children: [
        SettingsSection(
          title: '团队配置',
          children: [
            Padding(
              padding: EdgeInsets.symmetric(horizontal: 14 * k, vertical: 10 * k),
              child: LabeledField(
                label: '团队名称',
                controller: _name,
                placeholder: '例如：核心开发组',
                onChanged: (_) {
                  if (_error != null) setState(() => _error = null);
                },
              ),
            ),
            SettingSwitch(
              title: '自动创建 worktree 分支隔离',
              value: _autoWorktree,
              onChanged: (v) => setState(() => _autoWorktree = v),
            ),
            Padding(
              padding: EdgeInsets.symmetric(horizontal: 14 * k, vertical: 10 * k),
              child: TeamIdleSleepPicker(
                note: '统筹保持在线不自动休眠；其余成员的 CLI 连续空闲达到设定时长后自动关闭以释放资源，下次派发任务时自动恢复会话。',
                value: _idleSleepMinutes,
                onChanged: (minutes) => setState(() => _idleSleepMinutes = minutes),
              ),
            ),
            SettingSwitch(
              title: '成员完成后通知统筹',
              note: '成员完成一轮工作或任务暂停时，将结论与改动的文件数发送给统筹验收。统筹正在工作时，在这一轮结束后合并发送。',
              value: _notifyLeader,
              onChanged: (v) => setState(() => _notifyLeader = v),
            ),
            if (teamWatchdogSupported(widget.controller.space.capabilities))
              Padding(
                padding: EdgeInsets.symmetric(horizontal: 14 * k, vertical: 10 * k),
                child: TeamWatchdogProfilePicker(
                  value: _watchdogProfile,
                  onChanged: (profile) => setState(() => _watchdogProfile = profile),
                ),
              ),
            // 團隊規則（只有使用者在頁面上改）：讀到團隊之前不顯示；執行內核還沒有這個功能時寫明不支持、點不進去。
            if (widget.controller.rulesKnown)
              switch (widget.controller.rules) {
                final rules? => Entry(
                  label: '团队规则',
                  value: teamRulesSummary(rules),
                  onTap: () => unawaited(openTeamRules(context, widget.controller)),
                ),
                null => const Entry(label: '团队规则', value: '当前执行内核不支持'),
              },
          ],
        ),
        Container(
          padding: EdgeInsets.all(12 * k),
          decoration: BoxDecoration(
            color: mix(c.destructive, 0.08, c.bg),
            border: Border.all(color: mix(c.destructive, 0.3, c.border), width: k),
            borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 8 * k,
            children: [
              Text(
                '结束或归档团队',
                style: TapText.sans(12.5, weight: FontWeight.w600, color: c.destructive),
              ),
              Text('仅归档团队时，成员会话保留在侧栏中；选择结束全部会话将同时结束运行中的成员 CLI。', style: TapText.sans(11.6, height: 17.5, color: c.fg2)),
              Container(
                decoration: BoxDecoration(
                  color: c.bg,
                  border: Border.all(color: c.border, width: k),
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                ),
                child: SettingSwitch(
                  title: '自动清理已合并的 worktree 分支',
                  note: '仅删除已合并且没有未提交改动的分支；CLI 仍在运行的成员不清理，未合并的改动会保留',
                  value: _cleanupMerged,
                  onChanged: (v) => setState(() => _cleanupMerged = v),
                ),
              ),
              if (_confirming)
                Container(
                  key: _confirmBox,
                  width: double.infinity,
                  padding: EdgeInsets.symmetric(vertical: 12 * k, horizontal: 14 * k),
                  decoration: BoxDecoration(
                    color: c.bg,
                    border: Border.all(color: mix(c.destructive, 0.35, c.border), width: k),
                    borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 10 * k,
                    children: [
                      Text(
                        archiveConfirmText(
                          widget.controller.summary ?? widget.summary,
                          widget.controller.changes,
                          cleanup: _cleanupMerged,
                          changesError: widget.controller.changesError,
                        ),
                        style: TapText.sans(12.2, height: 19.0, color: c.fg),
                      ),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        spacing: 8 * k,
                        children: [
                          TapButton(
                            label: '取消',
                            small: true,
                            onPressed: _busy ? null : () => setState(() => _confirming = false),
                          ),
                          ArmedDangerButton(
                            label: _archiving == 'terminate' ? '正在结束…' : '结束并归档',
                            onPressed: _busy ? null : () => unawaited(_archive(terminate: true)),
                          ),
                        ],
                      ),
                    ],
                  ),
                )
              else
                Wrap(
                  spacing: 8 * k,
                  runSpacing: 6 * k,
                  children: [
                    TapButton(
                      label: '仅归档团队',
                      small: true,
                      busy: _archiving == 'archive',
                      onPressed: _busy ? null : () => unawaited(_archive(terminate: false)),
                    ),
                    TapButton(
                      label: '结束全部会话并归档',
                      small: true,
                      quietDanger: true,
                      onPressed: _busy ? null : _askTerminate,
                    ),
                  ],
                ),
            ],
          ),
        ),
        if (_error != null) _SheetError(_error!),
      ],
    );
    return Padding(
      padding: EdgeInsets.only(bottom: keyboard),
      child: Column(
        mainAxisSize: mobile ? MainAxisSize.max : MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Flexible(
            child: SingleChildScrollView(padding: EdgeInsets.fromLTRB(18 * k, 18 * k, 18 * k, 14 * k), child: content),
          ),
          Container(
            padding: EdgeInsets.fromLTRB(
              18 * k,
              10 * k,
              18 * k,
              12 * k + (mobile && keyboard == 0 ? MediaQuery.viewPaddingOf(context).bottom : 0),
            ),
            decoration: BoxDecoration(
              border: Border(
                top: BorderSide(color: c.border, width: k),
              ),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              spacing: 8 * k,
              children: [
                TapButton(label: '关闭', onPressed: () => Navigator.of(context).pop()),
                TapButton(
                  label: '保存更改',
                  primary: true,
                  busy: saving,
                  onPressed: _busy ? null : () => unawaited(_save()),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 添加團隊成員：名稱、CLI、模型／思考強度／審批模式／配置、worktree。添加中轉圈、按不下第二次；名稱空白時提示「请输入名称」，
/// 沒做成的原因寫在面板裡。換 CLI 時啟動選項與配置回到預設。
class TeamAddMemberSheet extends StatefulWidget {
  const TeamAddMemberSheet({
    super.key,
    required this.controller,
    required this.summary,
    required this.space,
    required this.onAdded,
  });

  final TeamController controller;
  final TeamSummary summary;
  final ServerSpace space;
  final ValueChanged<String> onAdded;

  @override
  State<TeamAddMemberSheet> createState() => _AddMemberSheetState();
}

class _AddMemberSheetState extends State<TeamAddMemberSheet> {
  late final TextEditingController _name = TextEditingController(text: _defaultMemberName());
  final _rolePrompt = TextEditingController();
  late final FieldAddons _rolePromptAddons = fieldAddonsFor(api: widget.space.api, agent: '');

  String _defaultMemberName() {
    final used = {for (final member in widget.summary.members) member.displayName.trim()};
    if (!used.contains('专项成员')) return '专项成员';
    var n = 2;
    while (used.contains('专项成员 $n')) {
      n++;
    }
    return '专项成员 $n';
  }

  late final List<String> _choices = () {
    final available = [
      for (final raw in widget.space.agents)
        if (raw['available'] != false && raw['id'] is String && raw['id'] != 'shell') raw['id'] as String,
    ];
    return available.isEmpty ? const ['claude', 'codex'] : available;
  }();
  late var _agent = _choices.first;
  StartOptions _start = startDefaults;
  String? _profile;
  late var _useWorktree = widget.summary.autoWorktree;
  var _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    ensureTeamModels(widget.space, _agent, _onModelsLoaded);
  }

  void _onModelsLoaded() {
    if (mounted) setState(() {});
  }

  void _pickAgent(String id) {
    if (_agent == id) return;
    setState(() {
      _agent = id;
      _start = startDefaults;
      _profile = null;
    });
    ensureTeamModels(widget.space, id, _onModelsLoaded);
  }

  @override
  void dispose() {
    _name.dispose();
    _rolePrompt.dispose();
    super.dispose();
  }

  Future<void> _add() async {
    final label = _name.text.trim();
    if (label.isEmpty) {
      setState(() => _error = '请输入名称');
      return;
    }
    final others = [for (final member in widget.summary.members) member.displayName];
    if (teamMemberNameError(_name.text, others: others) case final nameErr?) {
      setState(() => _error = nameErr);
      return;
    }
    if (rolePromptError(_rolePrompt.text) case final tooLong?) {
      setState(() => _error = tooLong);
      return;
    }
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final defaultContextWindows = ViewPrefs.of(context).agentDefaultContextWindows;
    try {
      // 角色說明保存原文；成員實際收到時由執行內核依其 CLI 設定轉換。
      await widget.controller.addMember(
        TeamDraftMember(
          displayName: label,
          agent: _agent,
          useWorktree: _useWorktree,
          start: _start,
          profile: _profile,
          rolePrompt: _rolePrompt.text,
        ),
        defaultContextWindows: defaultContextWindows,
      );
      if (!mounted) return;
      widget.onAdded(label);
    } catch (failure) {
      if (mounted) setState(() => _error = teamFailure(failure, '添加成员'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final mobile = UiScale.mobileOf(context);
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final menus = teamStartMenus(widget.space);
    final hasOptions = cliOf(_agent)?.options != null;
    return Padding(
      padding: EdgeInsets.only(bottom: keyboard),
      child: Column(
        mainAxisSize: mobile ? MainAxisSize.max : MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Flexible(
            child: SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(18 * k, 18 * k, 18 * k, 14 * k),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 14 * k,
                children: [
                  SettingsSection(
                    title: '成员配置',
                    children: [
                      Padding(
                        padding: EdgeInsets.symmetric(horizontal: 14 * k, vertical: 10 * k),
                        child: LabeledField(label: '成员名称', controller: _name, placeholder: '例如：前端主力'),
                      ),
                      // 舊的後端沒有角色說明（摘要的成員沒有 rolePrompt 一欄）時不放。
                      if (widget.summary.members.any((member) => member.hasRolePrompt))
                        Padding(
                          padding: EdgeInsets.symmetric(horizontal: 14 * k, vertical: 10 * k),
                          child: TeamRolePromptDraftField(
                            controller: _rolePrompt,
                            disabled: _busy,
                            addons: _rolePromptAddons,
                          ),
                        ),
                      Padding(
                        padding: EdgeInsets.symmetric(horizontal: 14 * k, vertical: 10 * k),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          spacing: 8 * k,
                          children: [
                            Text('执行 CLI', style: TapText.sans(12.5, height: 18.5, color: c.fg)),
                            Wrap(
                              spacing: 6 * k,
                              runSpacing: 6 * k,
                              children: [
                                for (final id in _choices)
                                  TeamChoice(
                                    label: agentLabel(id),
                                    selected: _agent == id,
                                    onTap: _busy ? null : () => _pickAgent(id),
                                  ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      if (hasOptions)
                        Padding(
                          padding: EdgeInsets.symmetric(horizontal: 14 * k, vertical: 10 * k),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            spacing: 6 * k,
                            children: [
                              Text('模型与权限', style: TapText.sans(12.5, height: 18.5, color: c.fg)),
                              TeamMemberOptionBar(
                                agent: _agent,
                                start: _start,
                                profile: _profile,
                                menus: menus,
                                disabled: _busy,
                                onChangeStart: (patch) => setState(() => _start = _start.apply(patch)),
                                onChangeProfile: (id) =>
                                    setState(() => _profile = id == null || id.isEmpty ? null : id),
                              ),
                            ],
                          ),
                        ),
                      if (widget.summary.autoWorktree)
                        SettingSwitch(
                          title: '分配独立 worktree 分支',
                          value: _useWorktree,
                          onChanged: (v) => setState(() => _useWorktree = v),
                        ),
                    ],
                  ),
                  if (_error != null) _SheetError(_error!),
                ],
              ),
            ),
          ),
          Container(
            padding: EdgeInsets.fromLTRB(
              18 * k,
              10 * k,
              18 * k,
              12 * k + (mobile && keyboard == 0 ? MediaQuery.viewPaddingOf(context).bottom : 0),
            ),
            decoration: BoxDecoration(
              border: Border(
                top: BorderSide(color: c.border, width: k),
              ),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              spacing: 8 * k,
              children: [
                TapButton(label: '取消', onPressed: _busy ? null : () => Navigator.of(context).pop()),
                TapButton(label: '添加成员', primary: true, busy: _busy, onPressed: _busy ? null : () => unawaited(_add())),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 團隊頁狀態列「更多 → 文件」打開的專案檔案瀏覽面板，直接復用會話頁的 [FilesPanel]。
class TeamFilesSheet extends StatefulWidget {
  const TeamFilesSheet({
    super.key,
    required this.space,
    required this.session,
    required this.projectId,
    required this.projectName,
  });

  final ServerSpace space;
  final String session;
  final String projectId;
  final String? projectName;

  @override
  State<TeamFilesSheet> createState() => _TeamFilesSheetState();
}

class _TeamFilesSheetState extends State<TeamFilesSheet> {
  var _view = const InspectorView(tab: InspectorTab.files);

  @override
  Widget build(BuildContext context) => FilesPanel(
    space: widget.space,
    session: widget.session,
    projectId: widget.projectId,
    projectName: widget.projectName,
    files: null,
    view: _view,
    sheet: false,
    onView: (patch) => setState(() => _view = patch(_view)),
  );
}

/// 面板裡沒做成的原因（紅字，前面一個提示圖示）。
class _SheetError extends StatelessWidget {
  const _SheetError(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 6,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: TapIconView(TapIcon.circleAlert, size: 14, color: c.destructive),
        ),
        Expanded(
          child: Text(text, style: TapText.sans(11.8, height: 17.5, color: c.destructive)),
        ),
      ],
    );
  }
}
