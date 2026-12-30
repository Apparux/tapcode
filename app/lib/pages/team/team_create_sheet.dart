// 新建多 Agent 團隊協作面板：選擇專案、團隊名稱、一鍵套用預設編制模板並自由增刪成員與切換 CLI / worktree 隔離。
// 手機上鍵盤打開時整塊讓出鍵盤的高（App 沒有全域讓位）：內容在上面捲，下面的欄位與「创建团队」不被遮住。
// 面板建在哪一台照專案所屬的伺服器（工作區的 `_openNewTeam` 選好 ServerSpace 再打開）。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../api/models.dart';
import '../../cli/index.dart' show cliOf;
import '../../logic/new_draft.dart' show StartMenus;
import '../../logic/settings_nav.dart' show agentLabel;
import '../../logic/team.dart';
import '../../state/teams.dart';
import '../../state/workspace.dart';
import '../../theme/theme.dart';
import '../../ui/agent_icon.dart';
import '../../ui/context_menu.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/sheet.dart';
import '../../ui/ui_scale.dart';
import '../../ui/view_prefs.dart';
import '../session/addon_field.dart' show FieldAddons, fieldAddonsFor;
import '../settings/parts.dart' show SettingsSection, SettingRow, SettingSwitch;
import 'team_member_options.dart';
import 'team_role_prompt.dart';
import 'team_tap.dart';
import 'team_watchdog.dart';

/// 打開「新建团队」面板；建立成功回傳 [TeamDetail]，取消回傳 null。
Future<TeamDetail?> showCreateTeamSheet(BuildContext context, {required ServerSpace space, String? initialProjectId}) {
  return showSheet<TeamDetail>(
    context,
    title: '新建团队协作',
    width: 620,
    builder: (context) => _CreateTeamBody(space: space, initialProjectId: initialProjectId),
  );
}

class _CreateTeamBody extends StatefulWidget {
  const _CreateTeamBody({required this.space, this.initialProjectId});

  final ServerSpace space;
  final String? initialProjectId;

  @override
  State<_CreateTeamBody> createState() => _CreateTeamBodyState();
}

class _CreateTeamBodyState extends State<_CreateTeamBody> {
  final _name = TextEditingController(text: '核心开发组');
  String? _projectId;
  var _autoWorktree = true;
  var _idleSleepMinutes = 10;
  var _watchdogProfile = 'standard';
  var _selectedTpl = teamTemplates.first.id;
  late List<TeamDraftMember> _members;
  final _nameControllers = <TextEditingController>[];

  /// 每位成員的角色說明（跟名稱欄位一樣一位一個，換模板、刪成員時跟著換）。
  final _promptControllers = <TextEditingController>[];
  final _rowKeys = <GlobalKey>[];
  late List<TeamDraftMember> _templateBaseline;
  TeamTemplate? _pendingTemplate;
  int? _errorMemberIndex;
  int? _expandPromptIndex;
  var _expandPromptNonce = 0;
  var _submitting = false;
  String? _error;

  List<Project> get _projects => widget.space.projects;

  List<String> get _agentChoices {
    final ids = <String>[];
    for (final raw in widget.space.agents) {
      final id = raw['id'] as String?;
      final avail = raw['available'] != false;
      if (id != null && id != 'shell' && avail && !ids.contains(id)) ids.add(id);
    }
    if (ids.isEmpty) return const ['claude', 'codex'];
    return ids;
  }

  /// 將模板成員映射至本機實際可用的 CLI：若模板預設的 CLI（例如 agy）在本機不可用，自動改為可用 CLI。
  List<TeamDraftMember> _resolveTemplateMembers(TeamTemplate tpl) {
    final available = _agentChoices;
    return [
      for (final (idx, member) in tpl.members.indexed)
        member.copyWith(agent: available.contains(member.agent) ? member.agent : available[idx % available.length]),
    ];
  }

  @override
  void initState() {
    super.initState();
    _projectId = widget.initialProjectId ?? _projects.firstOrNull?.id;
    _members = _resolveTemplateMembers(teamTemplates.first);
    _templateBaseline = [..._members];
    _rebuildMemberControllers();
    _ensureAllModels();
  }

  void _onModelsLoaded() {
    if (mounted) setState(() {});
  }

  void _ensureAllModels() {
    for (final agent in {for (final m in _members) m.agent}) {
      ensureTeamModels(widget.space, agent, _onModelsLoaded);
    }
  }

  void _rebuildMemberControllers() {
    _retire([..._nameControllers, ..._promptControllers]);
    _nameControllers
      ..clear()
      ..addAll([for (final member in _members) TextEditingController(text: member.displayName)]);
    _promptControllers
      ..clear()
      ..addAll([for (final member in _members) TextEditingController(text: member.rolePrompt)]);
    _rowKeys
      ..clear()
      ..addAll([for (var i = 0; i < _members.length; i++) GlobalKey()]);
  }

  /// 使用者是否已對模板產生的成員編制做出修改（修改過再切模板須先確認）。
  bool _hasEditedMembers() {
    if (_members.length != _templateBaseline.length) return true;
    for (var i = 0; i < _members.length; i++) {
      final base = _templateBaseline[i];
      final cur = _members[i];
      if (_nameControllers[i].text.trim() != base.displayName.trim()) return true;
      if (_promptControllers[i].text.trim() != base.rolePrompt.trim()) return true;
      if (cur.agent != base.agent ||
          cur.useWorktree != base.useWorktree ||
          cur.profile != base.profile ||
          cur.start != base.start) {
        return true;
      }
    }
    return false;
  }

  void _scrollToMember(int index) {
    if (index < 0 || index >= _rowKeys.length) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final target = _rowKeys[index].currentContext;
      if (target == null || !target.mounted) return;
      unawaited(Scrollable.ensureVisible(target, alignment: 0.25, duration: const Duration(milliseconds: 200)));
    });
  }

  /// 換下來的欄位：這一格的輸入框還接著它，畫完下一格（輸入框換上新的）再收掉。
  void _retire(List<TextEditingController> controllers) {
    if (controllers.isEmpty) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      for (final ctrl in controllers) {
        ctrl.dispose();
      }
    });
  }

  @override
  void dispose() {
    _name.dispose();
    for (final ctrl in [..._nameControllers, ..._promptControllers]) {
      ctrl.dispose();
    }
    super.dispose();
  }

  void _requestTemplate(TeamTemplate tpl) {
    if (tpl.id == _selectedTpl) return;
    if (_hasEditedMembers()) {
      setState(() => _pendingTemplate = tpl);
      return;
    }
    _applyTemplate(tpl);
  }

  void _applyTemplate(TeamTemplate tpl) {
    setState(() {
      _selectedTpl = tpl.id;
      _pendingTemplate = null;
      _members = _resolveTemplateMembers(tpl);
      _templateBaseline = [..._members];
      _rebuildMemberControllers();
      _error = null;
      _errorMemberIndex = null;
      _expandPromptIndex = null;
    });
    _ensureAllModels();
  }

  void _addMember() {
    if (_members.length >= 12) return;
    final available = _agentChoices;
    final nextAgent = available[_members.length % available.length];
    final existingNames = {for (final c in _nameControllers) c.text.trim()};
    var idx = _members.length;
    var candidate = '协作成员 $idx';
    while (existingNames.contains(candidate)) {
      idx++;
      candidate = '协作成员 $idx';
    }
    final next = TeamDraftMember(displayName: candidate, agent: nextAgent, useWorktree: true);
    setState(() {
      _members = [..._members, next];
      _nameControllers.add(TextEditingController(text: next.displayName));
      _promptControllers.add(TextEditingController());
      _rowKeys.add(GlobalKey());
      _pendingTemplate = null;
    });
    ensureTeamModels(widget.space, nextAgent, _onModelsLoaded);
  }

  void _removeMember(int index) {
    if (index == 0 || _members.length <= 2) return;
    setState(() {
      _members = [..._members]..removeAt(index);
      _retire([_nameControllers.removeAt(index), _promptControllers.removeAt(index)]);
      _rowKeys.removeAt(index);
      if (_errorMemberIndex == index) _errorMemberIndex = null;
      if (_expandPromptIndex == index) _expandPromptIndex = null;
      _pendingTemplate = null;
    });
  }

  void _updateMember(int index, TeamDraftMember next) {
    final prevAgent = _members[index].agent;
    setState(() {
      _members = [..._members]..[index] = next;
    });
    if (next.agent != prevAgent) {
      ensureTeamModels(widget.space, next.agent, _onModelsLoaded);
    }
  }

  Future<void> _submit() async {
    final teamName = _name.text.trim();
    final projectId = _projectId;
    if (teamName.isEmpty) {
      setState(() => _error = '请输入团队名称');
      return;
    }
    if (_submitting) return;
    if (projectId == null || projectId.isEmpty) {
      setState(() => _error = '请先选择所属项目');
      return;
    }
    final synced = <TeamDraftMember>[];
    final seenNames = <String>{};
    for (var i = 0; i < _members.length; i++) {
      final label = _nameControllers[i].text.trim();
      if (label.isEmpty) {
        setState(() {
          _error = '请输入第 ${i + 1} 位成员的名称';
          _errorMemberIndex = i;
        });
        _scrollToMember(i);
        return;
      }
      if (!seenNames.add(label)) {
        setState(() {
          _error = '成员名称「$label」重复，请修改第 ${i + 1} 位成员的名称';
          _errorMemberIndex = i;
        });
        _scrollToMember(i);
        return;
      }
      if (rolePromptError(_promptControllers[i].text) case final tooLong?) {
        setState(() {
          _error = '第 ${i + 1} 位成员的$tooLong';
          _errorMemberIndex = i;
          _expandPromptIndex = i;
          _expandPromptNonce++;
        });
        _scrollToMember(i);
        return;
      }
      synced.add(
        _members[i].copyWith(
          displayName: label,
          role: i == 0 ? 'leader' : 'member',
          rolePrompt: _promptControllers[i].text,
        ),
      );
    }
    setState(() {
      _submitting = true;
      _error = null;
      _errorMemberIndex = null;
    });
    final canWatchdog = teamWatchdogSupported(widget.space.capabilities);
    final defaultContextWindows = ViewPrefs.of(context).agentDefaultContextWindows;
    try {
      // 角色說明保存使用者原文；成員實際收到時由執行內核依其 CLI 設定轉換。
      final detail = await createTeamOnSpace(
        widget.space,
        projectId: projectId,
        name: teamName,
        autoWorktree: _autoWorktree,
        idleSleepMinutes: _idleSleepMinutes,
        watchdogProfile: canWatchdog ? _watchdogProfile : null,
        members: synced,
        defaultContextWindows: defaultContextWindows,
      );
      if (mounted) Navigator.of(context).pop(detail);
    } catch (failure) {
      if (mounted) setState(() => _error = teamFailure(failure, '创建团队'));
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final mobile = UiScale.mobileOf(context);
    final project = _projects.where((p) => p.id == _projectId).firstOrNull;
    final agents = _agentChoices;
    final menus = teamStartMenus(widget.space);
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;

    return Padding(
      padding: EdgeInsets.only(bottom: keyboard),
      child: Column(
        mainAxisSize: mobile ? MainAxisSize.max : MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Flexible(
            child: SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(18 * k, 14 * k, 18 * k, 16 * k),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 14 * k,
                children: [
                  SettingsSection(
                    title: '基本信息',
                    children: [
                      SettingRow(
                        title: '所属项目',
                        trailing: Builder(
                          builder: (anchor) => TapButton(
                            label: project?.name ?? '暂无项目',
                            small: true,
                            onPressed: _projects.isEmpty
                                ? null
                                : () {
                                    final rect = overlayRect(anchor);
                                    showContextMenu(
                                      anchor,
                                      x: rect.left,
                                      y: rect.bottom + 4,
                                      items: [
                                        for (final item in _projects)
                                          MenuEntry(
                                            id: item.id,
                                            label: item.name,
                                            icon: item.id == _projectId ? TapIcon.check : TapIcon.folder,
                                            run: () => setState(() => _projectId = item.id),
                                          ),
                                      ],
                                    );
                                  },
                          ),
                        ),
                      ),
                      Padding(
                        padding: EdgeInsets.symmetric(horizontal: 14 * k, vertical: 10 * k),
                        child: LabeledField(label: '团队名称', controller: _name, placeholder: '例如：核心开发组'),
                      ),
                      SettingSwitch(
                        title: '自动创建 worktree 分支隔离',
                        note: '为非统筹成员分配独立分支，避免多人并行写代码冲突',
                        value: _autoWorktree,
                        onChanged: (value) => setState(() => _autoWorktree = value),
                      ),
                      Padding(
                        padding: EdgeInsets.symmetric(horizontal: 14 * k, vertical: 10 * k),
                        child: TeamIdleSleepPicker(
                          note: '统筹保持在线不自动休眠；其余成员的 CLI 空闲达到设定时长后自动关闭以释放资源，下次派发任务时自动恢复原会话。',
                          value: _idleSleepMinutes,
                          onChanged: (minutes) => setState(() => _idleSleepMinutes = minutes),
                        ),
                      ),
                      if (teamWatchdogSupported(widget.space.capabilities))
                        Padding(
                          padding: EdgeInsets.symmetric(horizontal: 14 * k, vertical: 10 * k),
                          child: TeamWatchdogProfilePicker(
                            value: _watchdogProfile,
                            onChanged: (profile) => setState(() => _watchdogProfile = profile),
                          ),
                        ),
                    ],
                  ),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 8 * k,
                    children: [
                      Text(
                        '快速套用编制模板',
                        style: TapText.sans(11.6, height: 17.0, weight: FontWeight.w500, color: c.mutedFg),
                      ),
                      Wrap(
                        spacing: 6 * k,
                        runSpacing: 6 * k,
                        children: [
                          for (final tpl in teamTemplates)
                            TeamChoice(
                              label: tpl.label,
                              pill: true,
                              selected: _selectedTpl == tpl.id,
                              onTap: () => _requestTemplate(tpl),
                            ),
                        ],
                      ),
                      if (_pendingTemplate case final pending?)
                        Container(
                          key: const ValueKey('create-team-template-confirm'),
                          padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
                          decoration: BoxDecoration(
                            color: c.warning.withValues(alpha: 0.10),
                            border: Border.all(color: c.warning.withValues(alpha: 0.35), width: k),
                            borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            spacing: 6 * k,
                            children: [
                              Text(
                                '切换至「${pending.label}」将替换当前已编辑的成员编制，是否继续？',
                                style: TapText.sans(11.4, height: 16.5, color: c.fg),
                              ),
                              Row(
                                mainAxisAlignment: MainAxisAlignment.end,
                                spacing: 8 * k,
                                children: [
                                  TapButton(
                                    label: '取消',
                                    small: true,
                                    onPressed: () => setState(() => _pendingTemplate = null),
                                  ),
                                  TapButton(
                                    label: '确认切换',
                                    primary: true,
                                    small: true,
                                    onPressed: () => _applyTemplate(pending),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 8 * k,
                    children: [
                      Row(
                        children: [
                          Text(
                            '成员编制（${_members.length} 人，第一位是统筹）',
                            style: TapText.sans(11.6, height: 17.0, weight: FontWeight.w500, color: c.mutedFg),
                          ),
                          const Spacer(),
                          TapTextButton(label: '+ 添加成员', onPressed: _addMember),
                        ],
                      ),
                      for (var i = 0; i < _members.length; i++)
                        KeyedSubtree(
                          key: _rowKeys[i],
                          child: _MemberDraftRow(
                            // 照欄位認列：刪掉中間一位時，後面幾列的輸入框（焦點、游標）跟著自己的欄位走。
                            key: ObjectKey(_nameControllers[i]),
                            index: i,
                            member: _members[i],
                            controller: _nameControllers[i],
                            promptController: _promptControllers[i],
                            promptAddons: fieldAddonsFor(api: widget.space.api, agent: ''),
                            agents: agents,
                            menus: menus,
                            disabled: _submitting,
                            canRemove: i > 0 && _members.length > 2,
                            autoWorktree: _autoWorktree,
                            hasError: _errorMemberIndex == i,
                            expandPromptNonce: _expandPromptIndex == i ? _expandPromptNonce : 0,
                            onChange: (next) => _updateMember(i, next),
                            onRemove: () => _removeMember(i),
                          ),
                        ),
                    ],
                  ),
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
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 8 * k,
              children: [
                if (_error != null)
                  Row(
                    spacing: 6 * k,
                    children: [
                      TapIconView(TapIcon.circleAlert, size: 14, color: c.destructive),
                      Expanded(
                        child: Text(_error!, style: TapText.sans(11.8, height: 17.5, color: c.destructive)),
                      ),
                    ],
                  )
                else
                  Text('创建后不立即启动 CLI，成员在收到第一条消息或任务时启动。', style: TapText.sans(11.2, height: 16.0, color: c.mutedFg)),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  spacing: 8 * k,
                  children: [
                    TapButton(label: '取消', onPressed: _submitting ? null : () => Navigator.of(context).pop()),
                    TapButton(
                      label: '创建团队',
                      primary: true,
                      busy: _submitting,
                      onPressed: _submitting ? null : () => unawaited(_submit()),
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

class _MemberDraftRow extends StatelessWidget {
  const _MemberDraftRow({
    super.key,
    required this.index,
    required this.member,
    required this.controller,
    required this.promptController,
    required this.promptAddons,
    required this.agents,
    required this.menus,
    required this.disabled,
    required this.canRemove,
    required this.autoWorktree,
    this.hasError = false,
    this.expandPromptNonce = 0,
    required this.onChange,
    required this.onRemove,
  });

  final int index;
  final TeamDraftMember member;
  final TextEditingController controller;

  /// 這位成員的角色說明。
  final TextEditingController promptController;
  final FieldAddons promptAddons;
  final List<String> agents;
  final StartMenus menus;
  final bool disabled;
  final bool canRemove;
  final bool autoWorktree;
  final bool hasError;
  final int expandPromptNonce;
  final ValueChanged<TeamDraftMember> onChange;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final mobile = UiScale.mobileOf(context);
    final isLeader = index == 0;
    final hasOptions = cliOf(member.agent)?.options != null;

    final cliPicker = Builder(
      builder: (anchor) => TapButton(
        label: agentLabel(member.agent),
        small: true,
        onPressed: disabled
            ? null
            : () {
                final rect = overlayRect(anchor);
                showContextMenu(
                  anchor,
                  x: rect.left,
                  y: rect.bottom + 4,
                  items: [
                    for (final id in agents)
                      MenuEntry(
                        id: id,
                        label: agentLabel(id),
                        icon: id == member.agent ? TapIcon.check : null,
                        run: () => onChange(member.copyWith(agent: id)),
                      ),
                  ],
                );
              },
      ),
    );

    final leaderBadge = Container(
      padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: 3 * k),
      decoration: BoxDecoration(color: c.brandSoft, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
      child: Text(
        '统筹',
        style: TapText.sans(11.0, height: 15.0, weight: FontWeight.w600, color: c.brand),
      ),
    );

    final worktreeToggle = TeamTap(
      label: 'worktree 分支隔离',
      selected: autoWorktree && member.useWorktree,
      onTap: !disabled && autoWorktree ? () => onChange(member.copyWith(useWorktree: !member.useWorktree)) : null,
      radius: TapSizes.radiusSm * k,
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: 3 * k),
        decoration: BoxDecoration(
          color: autoWorktree && member.useWorktree ? c.brandSoft : c.bg,
          border: Border.all(color: c.border, width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 4 * k,
          children: [
            TapIconView(TapIcon.gitBranch, size: 11, color: autoWorktree && member.useWorktree ? c.brand : c.mutedFg),
            Text(
              'worktree',
              style: TapText.mono(10.5, height: 15.0, color: autoWorktree && member.useWorktree ? c.brand : c.mutedFg),
            ),
          ],
        ),
      ),
    );

    final optionBar = hasOptions
        ? TeamMemberOptionBar(
            agent: member.agent,
            start: member.start,
            profile: member.profile,
            menus: menus,
            disabled: disabled,
            onChangeStart: (patch) => onChange(member.copyWith(start: member.start.apply(patch))),
            onChangeProfile: (id) =>
                onChange(id == null || id.isEmpty ? member.copyWith(clearProfile: true) : member.copyWith(profile: id)),
          )
        : null;

    return Container(
      padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
      decoration: BoxDecoration(
        color: hasError ? c.destructive.withValues(alpha: 0.04) : c.surface,
        border: Border.all(color: hasError ? c.destructive : c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          Row(
            spacing: 8 * k,
            children: [
              AgentIcon(member.agent, size: 16),
              Expanded(
                child: _InlineField(
                  controller: controller,
                  hint: isLeader ? '统筹' : '成员名称',
                  label: '第 ${index + 1} 位成员的名称',
                ),
              ),
              if (!mobile) ...[cliPicker, if (isLeader) leaderBadge else worktreeToggle] else if (isLeader) leaderBadge,
              if (canRemove)
                TeamTap(
                  label: '移除第 ${index + 1} 位成员',
                  onTap: disabled ? null : onRemove,
                  radius: TapSizes.radiusSm * k,
                  minSize: touch ? 36 : null,
                  child: Padding(
                    padding: EdgeInsets.all(4 * k),
                    child: TapIconView(TapIcon.trash2, size: 14, color: c.mutedFg),
                  ),
                )
              else if (!mobile)
                SizedBox(width: touch ? 36 : 22 * k),
            ],
          ),
          if (mobile)
            Wrap(
              spacing: 6 * k,
              runSpacing: 6 * k,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [cliPicker, if (!isLeader) worktreeToggle, ?optionBar],
            )
          else if (optionBar != null)
            Padding(
              padding: EdgeInsets.only(left: 24 * k),
              child: optionBar,
            ),
          Padding(
            padding: EdgeInsets.only(left: mobile ? 0 : 24 * k),
            child: TeamRolePromptDraftField(
              controller: promptController,
              disabled: disabled,
              label: '第 ${index + 1} 位成员的角色说明',
              expandNonce: expandPromptNonce,
              addons: promptAddons,
            ),
          ),
        ],
      ),
    );
  }
}

/// 成員列裡的名稱欄位：共用的 [FieldBox]，焦點由這一格自己拿。不另外聽 controller（以前自己掛監聽，沒有 didUpdateWidget，
/// 換模板或刪成員後監聽還掛在舊的 controller 上）；換了 controller 時 FieldBox 的輸入框照新的畫。
class _InlineField extends StatefulWidget {
  const _InlineField({required this.controller, required this.hint, required this.label});

  final TextEditingController controller;
  final String hint;

  /// 讀屏念的名稱（第幾位成員的名稱）。
  final String label;

  @override
  State<_InlineField> createState() => _InlineFieldState();
}

class _InlineFieldState extends State<_InlineField> {
  final _focus = FocusNode();

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Semantics(
    label: widget.label,
    textField: true,
    child: FieldBox(controller: widget.controller, focus: _focus, placeholder: widget.hint),
  );
}
