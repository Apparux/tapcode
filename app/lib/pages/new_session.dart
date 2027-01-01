// 新会话頁：上面「新会话／历史对话」兩個分頁。
// - 新会话：選 CLI（那台找不到的淡掉、寫「未找到」）、項目（也能在這裡新增：選在哪台、選執行機器上的目錄、取名稱）、
//   在新的 worktree 里、继续最近的对话、启动参数，看將要執行的命令，按「开始会话」在項目那台開一個會話。
// - 历史对话：哪個 CLI、哪個項目（或所有目录）的對話，點了用 CLI 自己的恢復參數在原目錄接著做（目錄還不是項目時先以
//   目錄名建立），已經開著的直接打開。
// 對應 web/src/NewSession.tsx 與 App.tsx 裡 `sheet?.kind === 'new'` 那一頁（手機是從右推入的一頁，電腦是置中的對話框，
// 見 ui/sheet.dart）；歷史清單、選目錄、worktree 的欄位在 history_list.dart、directory_picker.dart、
// worktree_fields.dart，純邏輯在 logic/new_session.dart。數字照網頁端量的（app/tool/spec/measure.mjs 的 nsess 情境）。
// 多台伺服器：第一台記住的伺服器當成網頁端的「本机」，其他台的項目名稱後面寫是哪台（跟會話欄的本機一樣）。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../api/api.dart' show ApiError;
import '../api/models.dart';
import '../cli/index.dart' show StartOptions, StartPatch, cliOf, resolveLaunchContextWindow;
import '../logic/agent_kinds.dart';
import '../logic/new_draft.dart' show StartMenus, extraArgs;
import '../logic/new_session.dart';
import '../logic/plans.dart' show newCompareId;
import '../logic/pool.dart';
import '../logic/servers.dart' show isIdleDisconnected;
import '../logic/worktree.dart';
import '../logic/worktree_setup.dart';
import '../logic/github_issues.dart';
import '../state/prefs.dart';
import '../state/workspace.dart';
import '../theme/theme.dart';
import '../ui/controls.dart';
import '../ui/form.dart';
import '../ui/icon.dart';
import '../ui/sheet.dart';
import '../ui/toast.dart' show showToastIn;
import '../ui/ui_scale.dart';
import 'add_project_page.dart';
import 'history_list.dart';
import 'settings/pool_authorize_sheet.dart' show showPoolAuthorizeSheet;
import 'settings/pool_parts.dart' show PoolBranchChoiceCard;
import 'team/team_member_options.dart' show TeamMemberOptionBar, ensureTeamModels, teamModelsOf, teamStartMenus;
import 'github_issues_sheet.dart';
import 'worktree_fields.dart';
import 'worktree_setup_sheet.dart';

/// 打開時在哪個分頁。
enum NewSessionMode { create, history }

/// 打開新会话頁（網頁端 App.tsx 的 `setSheet({ kind: 'new', … })`）。開好會話時 [onCreated]、點了開著的對話時
/// [onOpen]，這一頁先收起再交給它們。新增專案由獨立分步頁 [showAddProjectPage] 處理。
Future<void> showNewSession(
  BuildContext context, {
  required Workspace workspace,
  Prefs? prefs,
  String? projectId,
  String? agent,
  bool resume = false,
  NewSessionMode mode = NewSessionMode.create,
  required void Function(Session session) onCreated,
  required ValueChanged<String> onOpen,
}) async {
  final title = ValueNotifier<String>(mode == NewSessionMode.history ? '历史对话' : '新会话');
  try {
    await showSheet<void>(
      context,
      title: title.value,
      liveTitle: title,
      builder: (context) => NewSession(
        workspace: workspace,
        prefs: prefs,
        initialProject: projectId,
        initialAgent: agent,
        initialContinue: resume,
        initialMode: mode,
        onModeChanged: (next) => title.value = next == NewSessionMode.history ? '历史对话' : '新会话',
        onCreated: onCreated,
        onOpen: onOpen,
      ),
    );
  } finally {
    title.dispose();
  }
}

class NewSession extends StatefulWidget {
  const NewSession({
    super.key,
    required this.workspace,
    this.prefs,
    this.initialProject,
    this.initialAgent,
    this.initialContinue = false,
    this.initialMode = NewSessionMode.create,
    this.onModeChanged,
    required this.onCreated,
    required this.onOpen,
  });

  final Workspace workspace;
  final Prefs? prefs;
  final String? initialProject;
  final String? initialAgent;

  /// 一打開就開著「继续最近的对话」。
  final bool initialContinue;
  final NewSessionMode initialMode;
  final ValueChanged<NewSessionMode>? onModeChanged;
  final void Function(Session session) onCreated;
  final ValueChanged<String> onOpen;

  @override
  State<NewSession> createState() => _NewSessionState();
}

class _NewSessionState extends State<NewSession> {
  late NewSessionMode _mode = widget.initialMode;

  /// 歷史對話：哪個 CLI 的、哪個項目的（null 是所有目錄）。
  late String _historyAgent;
  String? _historyScope;

  // 新會話的表單（預設值只在打開時算一次；之後項目清單變了也不會把你選的東西換掉）。
  late String _agent;
  late String _projectId;
  String? _executionServerId;
  final _executeKeys = PoolExecuteKeyTracker();
  PoolBranchChoicePrompt? _branchChoice;
  String? _branchChoiceError;
  String? _branchChoiceBusyMode;
  PoolBranchChoice? _pendingBranchChoice;
  PoolArchivePrompt? _archivePrompt;
  var _archivePromptUpdated = false;
  String? _archiveError;
  List<PoolShare> _localShares = const [];
  List<PoolPeer> _localPeers = const [];
  var _start = const StartOptions();
  String? _profile;
  late bool _resume = widget.initialContinue;
  final _extra = TextEditingController();
  var _argsOpen = false;
  var _worktree = false;
  final _worktreeName = TextEditingController();
  var _worktreeBase = '';
  GitHubIssue? _pickedIssue;
  String? _issueInitialPrompt;
  final _setupSummaries = <String, String?>{};
  final _startFocus = FocusNode();

  /// 按過送出（之後才寫檢查沒通過的原因；按鈕平常就停用）。
  var _attempted = false;
  var _submitting = false;
  String _launchError = '';
  String _launchPendingNotice = '';
  var _preparingWorktree = false;
  Timer? _worktreeHintTimer;

  /// 讀過的倉庫資訊（專案 ID → 內容與時間；網頁端的 staleTime 15 秒）。
  final _bases = <String, ({WorktreeBases bases, int at})>{};

  Workspace get _workspace => widget.workspace;

  /// 本機：第一台記住的伺服器。
  ServerSpace? get _local => _workspace.spaces.firstOrNull;

  ServerSpace? _spaceOfProject(String? id) =>
      id == null ? null : _workspace.spaces.where((space) => space.projects.any((item) => item.id == id)).firstOrNull;

  /// 專案在哪台：本機是 null，其他是那台的 ID（網頁端的 project.server）。
  String? _serverOf(String? projectId) {
    final space = _spaceOfProject(projectId);
    return space == null || space == _local ? null : space.server.id;
  }

  ServerSpace? _space(String? server) =>
      server == null ? _local : _workspace.spaces.where((space) => space.server.id == server).firstOrNull;

  String _serverName(String server) {
    final name = _space(server)?.server.name ?? '';
    return name.isEmpty ? '其他服务器' : name;
  }

  /// 項目的名稱：其他伺服器的後面寫是哪台。
  String _labelOf(Project project) {
    final server = _serverOf(project.id);
    return server == null ? project.name : '${project.name}（${_serverName(server)}）';
  }

  /// 那台的 CLI 清單；還沒讀到時先照接好的 CLI 與終端。
  List<Map<String, dynamic>> _agentsOf(ServerSpace? space) {
    final listed = space?.agents ?? const [];
    if (listed.isNotEmpty) return listed;
    return [
      for (final cli in clis) {'id': cli.id, 'name': cli.name, 'available': true},
      {'id': shellAgent, 'name': '终端', 'available': true},
    ];
  }

  bool _available(String id, List<Map<String, dynamic>> agents) =>
      agents.where((item) => item['id'] == id).firstOrNull?['available'] == true;

  /// CLI 給人看的名稱：接好的照適配器，終端寫「终端」，加進來的照那台給的名稱，都沒有時用 ID。
  String _nameOf(String id, [List<Map<String, dynamic>>? agents]) {
    final cli = cliOf(id);
    if (cli != null) return cli.name;
    if (isShell(id)) return '终端';
    final named = (agents ?? _agentsOf(_local)).where((item) => item['id'] == id).firstOrNull?['name'];
    return named is String && named.isNotEmpty ? named : id;
  }

  /// 有歷史對話的 CLI：本機有這個功能時，接好的、找得到的那些。
  List<String> _historyAgents() {
    final local = _local;
    if (local == null || local.capabilities['history'] != true) return const [];
    final agents = _agentsOf(local);
    return [
      for (final cli in clis)
        if (_available(cli.id, agents)) cli.id,
    ];
  }

  @override
  void initState() {
    super.initState();
    final projects = _workspace.projects;
    final initial = projects.where((item) => item.id == widget.initialProject).firstOrNull ?? projects.firstOrNull;
    final historyAgents = _historyAgents();
    _historyAgent = historyAgents.contains(widget.initialAgent)
        ? widget.initialAgent!
        : (historyAgents.firstOrNull ?? clis.first.id);
    _historyScope = initial?.id;
    _projectId = initial?.id ?? '';
    final targetAgents = _agentsOf(_targetSpace);
    final wanted = widget.initialAgent;
    _agent = wanted != null && _available(wanted, targetAgents)
        ? wanted
        : (targetAgents.where((item) => item['available'] == true).firstOrNull?['id'] as String? ?? shellAgent);
    for (final controller in [_extra, _worktreeName]) {
      controller.addListener(_changed);
    }
    _loadBases();
    _ensureModels();
    _loadLocalPoolInfo();
  }

  @override
  void dispose() {
    _worktreeHintTimer?.cancel();
    for (final controller in [_extra, _worktreeName]) {
      controller.dispose();
    }
    _startFocus.dispose();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  Future<void> _loadLocalPoolInfo() async {
    final local = _local;
    if (local == null || local.capabilities['kernelPool'] != true) return;
    try {
      final poolApi = PoolApi(local.api);
      final shares = await poolApi.listShares().then((s) => s.shares).catchError((_) => _localShares);
      final peers = await poolApi.listPeers().catchError((_) => _localPeers);
      if (!mounted) return;
      setState(() {
        _localShares = shares;
        _localPeers = peers;
      });
    } catch (_) {}
  }

  /// 讀所選專案的倉庫資訊（15 秒內讀過的不再讀）：是倉庫才有「在新的 worktree 里」。
  Future<void> _loadBases() async {
    final id = _projectId;
    if (id.isEmpty) return;
    final cached = _bases[id];
    final now = DateTime.now().millisecondsSinceEpoch;
    if (cached != null) {
      _offIfUnusable(cached.bases);
      if (now - cached.at < 15000) return;
    }
    final space = _spaceOfProject(id);
    if (space == null) return;
    try {
      final json = await space.api.get<Map<String, dynamic>>('/projects/${Uri.encodeComponent(id)}/worktree/bases');
      final bases = WorktreeBases.fromJson(json);
      if (!mounted) return;
      setState(() => _bases[id] = (bases: bases, at: DateTime.now().millisecondsSinceEpoch));
      if (_projectId == id) {
        _offIfUnusable(bases);
        if (bases.usable && space.capabilities['worktreeSetup'] == true) {
          unawaited(_loadWorktreeSetupSummary(space, id));
        }
      }
    } catch (_) {
      // 讀不到就當成不是倉庫（不畫這一塊）。
    }
  }

  Future<void> _loadWorktreeSetupSummary(ServerSpace space, String projectId) async {
    try {
      final json = await space.api.get<Map<String, dynamic>>(
        '/projects/${Uri.encodeComponent(projectId)}/worktree/setup',
      );
      if (!mounted) return;
      final state = WorktreeSetupState.fromJson(json);
      setState(() => _setupSummaries[projectId] = worktreeSetupSummary(state.config));
    } catch (_) {}
  }

  Future<void> _openWorktreeSetup(ServerSpace space, String projectId) async {
    final saved = await showWorktreeSetupSheet(
      context,
      api: space.api,
      projectId: projectId,
      onChanged: () => unawaited(_loadWorktreeSetupSummary(space, projectId)),
    );
    if (!mounted || saved == null) return;
    setState(() => _setupSummaries[projectId] = worktreeSetupSummary(saved.config));
  }

  Future<void> _pickIssue(ServerSpace space, String projectId, WorktreeBases bases) async {
    final picked = await showGitHubIssuesSheet(context, api: space.api, projectId: projectId);
    if (!mounted || picked == null) return;
    setState(() {
      _pickedIssue = picked;
      _issueInitialPrompt = formatIssueSessionPrompt(picked);
      if (bases.usable) {
        _worktree = true;
        _worktreeName.text = issueWorktreeSlug(picked.number, picked.title);
      }
    });
  }

  /// 不是倉庫（或還沒有提交）就關掉，送出時不會帶上。
  void _offIfUnusable(WorktreeBases bases) {
    if (!bases.usable && _worktree) setState(() => _worktree = false);
  }

  bool get _isLocalProjectSelected => _projectId.isNotEmpty && _serverOf(_projectId) == null;

  bool get _isRemoteExecution =>
      _isLocalProjectSelected &&
      _executionServerId != null &&
      _executionServerId!.isNotEmpty &&
      _workspace.spaceForServer(_executionServerId) != null;

  ServerSpace? get _targetSpace {
    if (_isRemoteExecution) {
      return _workspace.spaceForServer(_executionServerId) ?? _local;
    }
    return _spaceOfProject(_projectId) ?? _local;
  }

  StartMenus get _menus => teamStartMenus(_targetSpace);

  /// 目前選定的配置 ID（所選 CLI 支援配置且存在配置時帶入）。
  String? get _selectedProfile => cliOf(_agent)?.options == null ? null : _menus.defaultsOf(_agent, _profile)?.id;

  void _ensureModels() {
    ensureTeamModels(_targetSpace, _agent, () {
      if (!mounted) return;
      setState(_reconcileStart);
    });
  }

  /// 清理目前模型清單或伺服器不再支援的模型、思考強度、快速模式與配置 ID。
  void _reconcileStart() {
    final options = cliOf(_agent)?.options;
    if (options == null) return;
    final list = teamModelsOf(_targetSpace, _agent);
    var next = _start;
    // 跨伺服器切換專案且目標伺服器提供非空模型目錄時，若原模型 ID 不存在則退回預設。
    if (list != null &&
        list.models.isNotEmpty &&
        next.model != 'default' &&
        !options.models(list).any((item) => item.value == next.model)) {
      next = next.apply(const StartPatch(model: 'default'));
    }
    if (next.effort != 'auto' && !options.keepsEffort(list, next.model, next.effort)) {
      next = next.apply(const StartPatch(effort: 'auto'));
    }
    if (next.speed != 'auto' && options.fastSupported(list, next.model) == false) {
      next = next.apply(const StartPatch(speed: 'auto'));
    }
    final validProfile = _menus.defaultsOf(_agent, _profile)?.id;
    final nextProfile = _profile != null && _profile == validProfile ? _profile : null;
    _start = next;
    _profile = nextProfile;
  }

  void _setAgent(String id) {
    if (_agent == id) return;
    setState(() {
      _agent = id;
      _start = const StartOptions();
      _profile = null;
    });
    _ensureModels();
  }

  /// 換了專案：基於的分支回到那個專案目前的分支；跨伺服器時清理不再適用的配置並載入對應模型清單。
  void _setProject(String id) {
    final prevSpace = _targetSpace;
    final notLocal = _serverOf(id) != null;
    setState(() {
      _projectId = id;
      _executeKeys.reset();
      _branchChoice = null;
      _branchChoiceError = null;
      _branchChoiceBusyMode = null;
      _pendingBranchChoice = null;
      _archivePrompt = null;
      _archivePromptUpdated = false;
      _archiveError = null;
      if (notLocal) _executionServerId = null;
      _worktreeBase = '';
      _pickedIssue = null;
      _issueInitialPrompt = null;
    });
    if (prevSpace != _targetSpace) {
      setState(_reconcileStart);
    }
    _loadBases();
    _ensureModels();
  }

  Future<void> _selectExecutionServer(String? serverId) async {
    final prevSpace = _targetSpace;
    setState(() {
      _executionServerId = (serverId == null || serverId.isEmpty) ? null : serverId;
      _executeKeys.reset();
      _branchChoice = null;
      _branchChoiceError = null;
      _branchChoiceBusyMode = null;
      _pendingBranchChoice = null;
      _archivePrompt = null;
      _archivePromptUpdated = false;
      _archiveError = null;
      _launchError = '';
      _launchPendingNotice = '';
      if (_executionServerId != null) {
        _worktree = false;
        _resume = false;
      }
    });
    if (prevSpace != _targetSpace) {
      final targetAgents = _agentsOf(_targetSpace);
      if (!_available(_agent, targetAgents)) {
        final fallback = targetAgents.where((i) => i['available'] == true).firstOrNull?['id'] as String?;
        if (fallback != null) _agent = fallback;
      }
      setState(_reconcileStart);
      _ensureModels();
    }
    if (serverId == null || serverId.isEmpty) return;
    unawaited(_workspace.wakeRelayIfIdle(serverId));
    final project = _workspace.projects.where((p) => p.id == _projectId).firstOrNull;
    if (project == null) return;
    final share = findPoolShareForPath(_localShares, project.path);
    final execSpace = _workspace.spaceForServer(serverId);
    final authorized = isServerAuthorizedOnShare(
      share,
      serverId: serverId,
      backendId: execSpace?.remote?.backendId,
      peers: _localPeers,
    );
    if (!authorized && mounted) {
      await _openAuthorize(project, focusServerId: serverId);
    }
  }

  /// 打開授權面板；關閉後 [focusServerId] 那一台已授權時回 true。
  Future<bool> _openAuthorize(Project project, {String? focusServerId}) async {
    final updated = await showPoolAuthorizeSheet(
      context,
      workspace: _workspace,
      project: project,
      focusServerId: focusServerId,
      onChanged: () => unawaited(_loadLocalPoolInfo()),
    );
    if (!mounted) return false;
    if (updated != null) {
      setState(() {
        final idx = _localShares.indexWhere((s) => s.id == updated.id);
        _localShares = idx < 0
            ? [..._localShares, updated]
            : [..._localShares.sublist(0, idx), updated, ..._localShares.sublist(idx + 1)];
      });
    }
    unawaited(_loadLocalPoolInfo());
    return isServerAuthorizedOnShare(
      updated,
      serverId: focusServerId,
      backendId: focusServerId == null ? null : _workspace.spaceForServer(focusServerId)?.remote?.backendId,
      peers: _localPeers,
    );
  }

  /// 打開獨立的「添加项目」分步頁：點「完成」維持原選擇（若打開前尚無已選專案則自動選中，不聚焦提交鈕）；
  /// 點「在此项目开始会话」選中新專案並聚焦提交鈕。
  Future<void> _openAddProject() async {
    final outcome = await showAddProjectPage(context, workspace: _workspace, initialServer: _serverOf(_projectId));
    if (outcome == null || !mounted) return;
    if (!outcome.startSession) {
      if (_projectId.isEmpty) {
        _setProject(outcome.project.id);
      } else {
        setState(() {});
      }
      return;
    }
    _setProject(outcome.project.id);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _startFocus.requestFocus();
    });
  }

  ({int? contextWindow, StartOptions start}) _resolvedLaunch(ServerSpace? space) => resolveLaunchContextWindow(
    agent: _agent,
    start: _start,
    extraArgs: extraArgs(_extra.text),
    models: teamModelsOf(space, _agent),
    agyDefaultContextWindow: widget.prefs?.agentDefaultContextWindow('agy'),
  );

  List<String> get _args => launchArgs(
    agent: _agent,
    resume: _resume,
    extra: _extra.text,
    worktree: _worktree,
    start: _resolvedLaunch(_targetSpace).start,
  );

  /// 所選專案那台的 CLI（沒選專案時是本機的）。
  List<Map<String, dynamic>> get _hereAgents => _agentsOf(_targetSpace);

  String? _launchProblem() => launchProblem(
    projectId: _projectId,
    agent: _agent,
    name: _nameOf(_agent, _hereAgents),
    agents: _hereAgents,
    worktree: _worktree,
    worktreeName: _worktreeName.text,
  );

  /// 收起這一頁，再交給工作區（打開會話）。
  void _done(VoidCallback then) {
    Navigator.of(context).pop();
    then();
  }

  Future<void> _submit({PoolBranchChoice? branchChoice, PoolArchiveConfirm? archiveConfirm}) async {
    if (_submitting) return;
    setState(() => _attempted = true);
    if (_launchProblem() != null) return;
    final space = _spaceOfProject(_projectId);
    if (space == null) return;
    if (_isRemoteExecution) {
      final project = _workspace.projects.where((p) => p.id == _projectId).firstOrNull;
      final execServerId = _executionServerId!;
      final execSpace = _workspace.spaceForServer(execServerId);
      if (project != null && execSpace != null) {
        final share = findPoolShareForPath(_localShares, project.path);
        final authorized = isServerAuthorizedOnShare(
          share,
          serverId: execServerId,
          backendId: execSpace.remote?.backendId,
          peers: _localPeers,
        );
        // 按了開始才發現還沒授權：授權好就接著開始，取消時留在這裡。
        if (!authorized && !await _openAuthorize(project, focusServerId: execServerId)) return;
        if (!mounted) return;
      }
    }
    _worktreeHintTimer?.cancel();
    setState(() {
      _submitting = true;
      _launchError = '';
      _launchPendingNotice = '';
      _preparingWorktree = false;
      _branchChoiceError = null;
      _branchChoiceBusyMode = branchChoice?.mode;
      _archiveError = null;
    });
    if (!_isRemoteExecution && _worktree) {
      _worktreeHintTimer = Timer(worktreePrepareHintDelay, () {
        if (mounted && _submitting) setState(() => _preparingWorktree = true);
      });
    }
    // 等回應的期間這一頁可能被換成新的一份：提示畫在先取得的最上層。
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    try {
      if (_isRemoteExecution && _local != null) {
        final execServerId = _executionServerId!;
        await _workspace.wakeRelayIfIdle(execServerId);
        final execSpace = _workspace.spaceForServer(execServerId) ?? space;
        final resolved = _resolvedLaunch(execSpace);
        final key = _executeKeys.resolve(branchChoice, newCompareId, archiveConfirm: archiveConfirm);
        final result = await PoolApi(_local!.api).executeRemote(
          idempotencyKey: key,
          projectId: _projectId,
          serverId: execServerId,
          agent: _agent,
          args: launchArgs(agent: _agent, resume: false, extra: _extra.text, worktree: false, start: resolved.start),
          profile: _selectedProfile,
          contextWindow: resolved.contextWindow,
          branchChoice: branchChoice,
          archiveConfirm: archiveConfirm,
        );
        if (result.archived case final archivedReport? when overlay != null) {
          showToastIn(overlay, archivedReport.noticeText(), success: true, duration: const Duration(seconds: 6));
        }
        if (result.archivedBranchNotice case final archivedMsg? when overlay != null) {
          showToastIn(overlay, archivedMsg, success: true, duration: const Duration(seconds: 6));
        }
        if (poolPresyncNotice(result.presync) case final notice? when overlay != null) {
          // 畫在最上層，換到會話之後還在。
          showToastIn(
            overlay,
            notice.title,
            note: notice.note,
            success: notice.success,
            duration: const Duration(seconds: 6),
          );
        }
        final targetServer = result.serverId.isNotEmpty ? result.serverId : execServerId;
        final remoteSession = result.session.copyWith(server: targetServer);
        if (execSpace.capabilities['sessionContextWindow'] != true && resolved.contextWindow != null) {
          widget.prefs?.setSessionContextWindow(remoteSession.id, resolved.contextWindow);
        }
        final localProj = _workspace.projects.where((p) => p.id == _projectId).firstOrNull;
        execSpace.acceptLaunchedSession(
          remoteSession,
          project: result.remoteProjectId.isNotEmpty
              ? Project(
                  id: result.remoteProjectId,
                  name: result.replica?.name.isNotEmpty == true ? result.replica!.name : (localProj?.name ?? ''),
                  path: result.replica?.path ?? '',
                )
              : null,
        );
        invalidateHistory();
        _branchChoice = null;
        _branchChoiceError = null;
        _pendingBranchChoice = null;
        _archivePrompt = null;
        _archivePromptUpdated = false;
        _archiveError = null;
        _executeKeys.reset();
        if (!mounted) return;
        _done(() => widget.onCreated(remoteSession));
        return;
      }
      final resolved = _resolvedLaunch(space);
      final session = await space.createSession(
        projectId: _projectId,
        agent: _agent,
        args: launchArgs(
          agent: _agent,
          resume: _resume,
          extra: _extra.text,
          worktree: _worktree,
          start: resolved.start,
        ),
        worktree: _worktree
            ? (name: _worktreeName.text.trim(), base: _worktreeBase.isEmpty ? null : _worktreeBase)
            : null,
        profile: _selectedProfile,
        contextWindow: resolved.contextWindow,
        initialPrompt: !terminalLike(_agent) ? _issueInitialPrompt : null,
      );
      if (space.capabilities['sessionContextWindow'] != true && resolved.contextWindow != null) {
        widget.prefs?.setSessionContextWindow(session.id, resolved.contextWindow);
      }
      // 新會話會改變歷史對話對應到的會話：清單下次打開時重讀。
      invalidateHistory();
      if (!mounted) return;
      _done(() => widget.onCreated(session));
    } catch (error) {
      if (mounted) {
        final archivePrompt = PoolArchivePrompt.fromApiError(error);
        final prompt = PoolBranchChoicePrompt.fromApiError(error);
        setState(() {
          if (archivePrompt != null) {
            _archivePrompt = archivePrompt;
            _archivePromptUpdated = archiveConfirm != null;
            _archiveError = null;
            _pendingBranchChoice = branchChoice ?? _pendingBranchChoice;
            _branchChoice = null;
            _branchChoiceError = null;
            _launchError = '';
          } else if (_archivePrompt != null && archiveConfirm != null) {
            _archiveError = error is ApiError ? error.message : error.toString();
            _launchError = '';
          } else if (prompt != null) {
            _archivePrompt = null;
            _archivePromptUpdated = false;
            _archiveError = null;
            _pendingBranchChoice = null;
            _branchChoice = prompt;
            _branchChoiceError = null;
            _launchError = '';
          } else if (_branchChoice != null && branchChoice != null) {
            if (error is ApiError && error.code == 'changed') {
              _branchChoice = null;
              _branchChoiceError = null;
              _executeKeys.reset();
              _launchError = error.message;
            } else {
              _branchChoiceError = error is ApiError ? error.message : error.toString();
              _launchError = '';
            }
          } else if (error is WorktreeCreatePendingException) {
            _launchPendingNotice = error.message;
            _launchError = '';
          } else {
            _launchError = error is ApiError ? error.message : error.toString();
          }
        });
      }
    } finally {
      _worktreeHintTimer?.cancel();
      _worktreeHintTimer = null;
      if (mounted) {
        setState(() {
          _submitting = false;
          _preparingWorktree = false;
          _branchChoiceBusyMode = null;
        });
      }
    }
  }

  /// 從歷史對話恢復：目錄還不是項目時先以目錄名建立項目，再用 CLI 自己的恢復參數啟動（清單是哪台的就在那台）。
  /// 錯誤由歷史清單自己顯示。
  Future<void> _resumeHistory(HistoryItem item) async {
    final server = _serverOf(_historyScope);
    final space = _space(server);
    if (space == null) return;
    var target =
        item.projectId ??
        _workspace.projects
            .where((project) => _serverOf(project.id) == server && project.path == item.cwd)
            .firstOrNull
            ?.id;
    if (target == null) {
      final created = await space.createProject(name: basename(item.cwd), path: item.cwd);
      target = created.id;
    }
    final session = await space.createSession(
      projectId: target,
      agent: item.agent,
      args: resumeArgs(item.agent, item.agentSessionId),
      // 這段對話以前在 Tap-Code 開過時，新的執行取代舊的那一筆。
      replaces: item.tapSessionId,
    );
    invalidateHistory();
    if (!mounted) return;
    _done(() => widget.onCreated(session));
  }

  @override
  Widget build(BuildContext context) => DefaultTextStyle.merge(
    // 行高多出來的空間上下平分（CSS 的 half-leading），不照字型的上下比例：字在每一列裡的高低才跟網頁端一樣。
    style: const TextStyle(leadingDistribution: TextLeadingDistribution.even),
    child: ListenableBuilder(listenable: _workspace, builder: (context, _) => _page(context)),
  );

  Widget _page(BuildContext context) {
    final k = cssPx(context);
    final mobile = UiScale.mobileOf(context);
    final media = MediaQuery.of(context);
    final keyboard = mobile ? media.viewInsets.bottom : 0.0;
    // 底部留白：手機上至少讓出 Home 指示條，鍵盤打開時 16（styles.css 的 .sheet-body）。
    final bottom = !mobile
        ? 20 * k
        : keyboard > 0
        ? 16.0
        : math.max(20.0, media.viewPadding.bottom);
    final historyAgents = _historyAgents();
    final history = historyAgents.isNotEmpty && _mode == NewSessionMode.history;
    final tabs = historyAgents.isEmpty
        ? null
        : ModeTabs<NewSessionMode>(
            label: '新会话或历史对话',
            tabs: const [(NewSessionMode.create, '新会话'), (NewSessionMode.history, '历史对话')],
            value: history ? NewSessionMode.history : NewSessionMode.create,
            onSelect: (mode) {
              setState(() => _mode = mode);
              widget.onModeChanged?.call(mode);
            },
          );
    return Padding(
      // 鍵盤打開時捲動區的底邊貼著鍵盤（網頁端的 --keyboard），有焦點的輸入框捲得到看得見的地方。
      padding: EdgeInsets.only(bottom: keyboard),
      child: CustomScrollView(
        // 電腦上的對話框高度跟著內容。
        shrinkWrap: !mobile,
        slivers: [
          SliverPadding(
            padding: EdgeInsets.fromLTRB(20 * k, 14 * k, 20 * k, bottom),
            sliver: SliverMainAxisGroup(
              slivers: history
                  ? _history(context, tabs!, historyAgents)
                  : [SliverToBoxAdapter(child: _form(context, tabs))],
            ),
          ),
        ],
      ),
    );
  }

  /// 「历史对话」那一頁：哪個 CLI、範圍、說明，底下是清單。
  List<Widget> _history(BuildContext context, Widget tabs, List<String> agents) {
    final k = cssPx(context);
    final projects = _workspace.projects;
    final server = _serverOf(_historyScope);
    final space = _space(server)!;
    final name = _nameOf(_historyAgent);
    return [
      SliverToBoxAdapter(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 18 * k,
          children: [
            tabs,
            if (agents.length > 1)
              UnderlineTabs<String>(
                label: '哪个 CLI 的历史对话',
                tabs: [for (final id in agents) (id, _nameOf(id))],
                value: _historyAgent,
                onSelect: (id) => setState(() => _historyAgent = id),
              ),
            ScopeChips<String?>(
              label: '范围',
              chips: [for (final item in projects) (item.id, _labelOf(item)), (null, '所有目录')],
              value: _historyScope,
              onSelect: (id) => setState(() => _historyScope = id),
            ),
            FormNote([
              ('这些对话由 $name 自己保存在执行机器上。点击后用 ', false),
              (cliOf(_historyAgent)?.resumeHint ?? '', true),
              (' 在原目录继续。', false),
            ]),
          ],
        ),
      ),
      SliverPadding(
        padding: EdgeInsets.only(top: 18 * k),
        sliver: HistoryList(
          api: space.api,
          agent: _historyAgent,
          name: name,
          projectId: _historyScope,
          projects: projects,
          sessions: _workspace.sessions,
          teams: _workspace.teams,
          server: space.group,
          onResume: _resumeHistory,
          onOpen: (id) => _done(() => widget.onOpen(id)),
        ),
      ),
    ];
  }

  ChoiceItem<String> _execChoiceFor(ServerSpace s, PoolShare? localShare) {
    final sid = s.relay ?? s.server.id;
    final remote = s.remote;
    final name = remote?.name.isNotEmpty == true ? remote!.name : s.server.name;
    final authorized = isServerAuthorizedOnShare(
      localShare,
      serverId: sid,
      backendId: remote?.backendId,
      peers: _localPeers,
    );
    final status = remote?.state == 'online'
        ? '已连接'
        : isIdleDisconnected(remote)
        ? '闲置待唤醒'
        : '连接已断开';
    return ChoiceItem(value: sid, title: name, note: '$status · ${authorized ? '已授权' : '未授权'}');
  }

  /// 「新会话」那一頁的表單。
  Widget _form(BuildContext context, Widget? tabs) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final projects = _workspace.projects;
    final project = projects.where((item) => item.id == _projectId).firstOrNull;
    final here = _hereAgents;
    final picked = here.where((item) => item['id'] == _agent).firstOrNull;
    final args = _args;
    final problem = _launchProblem();
    final bases = _isRemoteExecution ? null : _bases[_projectId]?.bases;
    final worktreeName = _worktreeName.text.trim();
    final error = _launchError.isNotEmpty ? _launchError : (_attempted ? problem ?? '' : '');
    final execRelays = [
      for (final s in _workspace.relays)
        if (s.remote != null && s.remote!.state != 'pairing') s,
    ];
    final showExecLocation =
        _isLocalProjectSelected && _local?.capabilities['kernelPool'] == true && execRelays.isNotEmpty;
    final localShare = project != null && _isLocalProjectSelected
        ? findPoolShareForPath(_localShares, project.path)
        : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 18 * k,
      children: [
        ?tabs,
        FieldSet(
          legend: 'CLI',
          children: [
            Segmented<String>(
              label: '使用哪个 CLI',
              items: [
                for (final item in here)
                  if (item['id'] case final String id)
                    SegmentItem(
                      value: id,
                      title: _nameOf(id, here),
                      note: item['available'] == true ? id : '未找到',
                      enabled: item['available'] == true,
                    ),
              ],
              value: _agent,
              onSelect: _setAgent,
            ),
          ],
        ),
        FieldSet(
          legend: '项目',
          children: [
            if (projects.isNotEmpty) ...[
              ChoiceList<String>(
                label: '项目',
                items: [
                  for (final item in projects)
                    ChoiceItem(value: item.id, title: _labelOf(item), note: shortPath(item.path)),
                ],
                value: _projectId,
                onSelect: _setProject,
              ),
              Align(
                alignment: Alignment.centerLeft,
                // `.field > .text-button`：往左 8，圖示跟上面的框對齊。
                child: Transform.translate(
                  offset: Offset(-8 * k, 0),
                  child: TapTextButton(
                    label: '添加项目…',
                    icon: TapIcon.folderPlus,
                    iconSize: 16 * k,
                    onPressed: () => unawaited(_openAddProject()),
                  ),
                ),
              ),
            ] else
              Container(
                padding: EdgeInsets.all(14 * k),
                decoration: BoxDecoration(
                  color: c.surface,
                  border: Border.all(color: c.border),
                  borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 10 * k,
                  children: [
                    Text(
                      '尚未添加项目',
                      style: TapText.sans(13.0, height: 18.5, weight: FontWeight.w500, color: c.fg),
                    ),
                    Text('添加一个项目文件夹后即可在此开始会话。', style: TapText.sans(11.8, height: 17.0, color: c.mutedFg)),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TapButton(
                        label: '添加项目…',
                        icon: TapIcon.folderPlus,
                        small: true,
                        onPressed: () => unawaited(_openAddProject()),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
        if (showExecLocation)
          FieldSet(
            legend: '执行位置',
            children: [
              ChoiceList<String>(
                label: '执行位置',
                items: [
                  const ChoiceItem(value: '', title: '本机', note: '在本地项目目录直接执行'),
                  for (final space in execRelays) _execChoiceFor(space, localShare),
                ],
                value: _executionServerId ?? '',
                onSelect: (val) => unawaited(_selectExecutionServer(val.isEmpty ? null : val)),
              ),
            ],
          ),
        if (cliOf(_agent)?.options != null)
          FieldSet(
            legend: '选项',
            children: [
              TeamMemberOptionBar(
                agent: _agent,
                start: _start,
                profile: _profile,
                menus: _menus,
                disabled: _submitting,
                onChangeStart: (patch) => setState(() => _start = _start.apply(patch)),
                onChangeProfile: (id) => setState(() => _profile = id),
              ),
            ],
          ),
        if (bases != null && bases.repo) ...[
          if (!_isRemoteExecution &&
              !terminalLike(_agent) &&
              _spaceOfProject(_projectId)?.capabilities['githubIssues'] == true)
            Row(
              spacing: 8 * k,
              children: [
                TapButton(
                  label: '从 Issue 开始',
                  icon: TapIcon.circleDot,
                  iconSize: 14 * k,
                  small: true,
                  onPressed: _submitting
                      ? null
                      : () => unawaited(_pickIssue(_spaceOfProject(_projectId)!, _projectId, bases)),
                ),
                if (_pickedIssue case final picked?) ...[
                  Expanded(
                    child: Text(
                      '已选 #${picked.number}：${picked.title}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(11.6071, height: 17.4107, color: c.fg2),
                    ),
                  ),
                  TapTextButton(
                    label: '清除',
                    size: 11.1429,
                    onPressed: () => setState(() {
                      _pickedIssue = null;
                      _issueInitialPrompt = null;
                    }),
                  ),
                ],
              ],
            ),
          WorktreeFields(
            key: ValueKey(_projectId),
            bases: bases,
            on: _worktree,
            name: _worktreeName,
            base: _worktreeBase,
            onSetup: _spaceOfProject(_projectId)?.capabilities['worktreeSetup'] == true
                ? () => unawaited(_openWorktreeSetup(_spaceOfProject(_projectId)!, _projectId))
                : null,
            setupSummary: _setupSummaries[_projectId],
            onToggle: (on) => setState(() {
              _worktree = on;
              if (on && _worktreeName.text.isEmpty) _worktreeName.text = suggestWorktreeName();
            }),
            onBase: (base) => setState(() => _worktreeBase = base),
            onSubmit: _submit,
          ),
        ],
        if (!_isRemoteExecution && resumes(_agent) && !_worktree)
          SwitchRow(
            title: '继续最近的对话',
            note: '由 ${_nameOf(_agent, here)} 自己恢复该项目最近一次对话，不是原进程继续运行',
            value: _resume,
            onChanged: (on) => setState(() => _resume = on),
          ),
        Disclosure(
          summary: '启动参数',
          open: _argsOpen,
          onToggle: () => setState(() => _argsOpen = !_argsOpen),
          child: LabeledField(label: '原生 CLI 参数，一行一个', controller: _extra, mono: true, lines: 3, placeholder: '可留空'),
        ),
        CommandPreview(
          command: commandLine(executableOf(_agent, picked), args),
          note: project == null
              ? null
              : shortPath(project.path, 48) +
                    (_worktree ? '/${worktreeDir(worktreeName.isEmpty ? '…' : worktreeName)}' : ''),
        ),
        if (_archivePrompt != null && _isRemoteExecution)
          PoolBranchChoiceCard.archive(
            archivePrompt: _archivePrompt!,
            archiveUpdated: _archivePromptUpdated,
            busy: _submitting,
            error: _archiveError,
            onArchiveConfirm: () =>
                unawaited(_submit(branchChoice: _pendingBranchChoice, archiveConfirm: _archivePrompt!.toConfirm())),
            onCancel: () => setState(() {
              _archivePrompt = null;
              _archivePromptUpdated = false;
              _archiveError = null;
              _pendingBranchChoice = null;
              _executeKeys.reset();
            }),
          )
        else if (_branchChoice != null && _isRemoteExecution)
          PoolBranchChoiceCard(
            serverName: _targetSpace?.remote?.name ?? _targetSpace?.server.name ?? _executionServerId ?? '',
            prompt: _branchChoice!,
            busy: _submitting,
            busyMode: _branchChoiceBusyMode,
            error: _branchChoiceError,
            onFollow: () => unawaited(
              _submit(
                branchChoice: PoolBranchChoice(mode: 'follow', branch: _branchChoice!.sourceBranch),
              ),
            ),
            onKeep: () => unawaited(
              _submit(
                branchChoice: PoolBranchChoice(mode: 'keep', branch: _branchChoice!.replicaBranch),
              ),
            ),
          ),
        if (error.isNotEmpty) FormError(error),
        if (_launchPendingNotice.isNotEmpty) FormNote([(_launchPendingNotice, false)]),
        if (_submitting && _preparingWorktree)
          Row(
            spacing: 8 * k,
            children: [
              Spinner(size: 13 * k, color: TapTheme.colorsOf(context).brand),
              Expanded(
                child: Semantics(
                  liveRegion: true,
                  child: Text(
                    worktreePreparingHint,
                    style: TapText.sans(12.0714, height: 18.1071, color: TapTheme.colorsOf(context).fg2),
                  ),
                ),
              ),
            ],
          ),
        TapButton(
          label: _submitting ? '正在启动' : '开始会话',
          icon: TapIcon.arrowRight,
          primary: true,
          block: true,
          spin: _submitting,
          focusNode: _startFocus,
          onPressed: _submitting || problem != null ? null : _submit,
        ),
        if (!here.any((item) => !isShell('${item['id']}') && item['available'] == true))
          FormNote([('执行机器尚未找到 ${clis.map((cli) => cli.name).join(' 或 ')}。安装并登录后重新连接，也可以先使用终端。', false)]),
      ],
    );
  }
}
