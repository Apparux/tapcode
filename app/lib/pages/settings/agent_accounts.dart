// 設定 → Agent → 某個 CLI 總覽裡的「登录账号」區塊。
// - 僅在 /api/v1/info 的 capabilities.agentAccounts 包含此 CLI 時顯示（舊後端與未支援 CLI 不顯示）。
// - 新增帳號：先說明會於終端登入並替換本機登入、未收錄時先收錄目前登入，再開啟 Tap-Code 終端會話執行 `agy acp --login` 並切換過去；
//   返回帳號頁時重讀清單，偵測到未收錄新登入即提示「检测到新的登录，请命名并收录」，同身分則顯示「此账号已收录」並標出既有帳號。
// - 切換帳號：使用 `POST /agents/{id}/account-switches` 與 `AccountSwitchPanel`（有會話運行中也能切換，不阻擋；
//   換完顯示各會話重新連線狀態與 `restartExternal` 外部重啟提示）；舊後端無 `agentAccountSwitches` 時平滑回退同步切換。
// - 支援改名、刪除非目前帳號與 `needs_manual` 解除（`formatManualLockReason` 去除重複前綴與「请通过设置页」）。
// - 所有確認與表單面板均用 showSheet（電腦置中對話框、手機自右側推入整頁，不從底部彈出）。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../api/api.dart' show ApiError;
import '../../logic/agent_accounts.dart';
import '../../logic/agent_profiles.dart' as profiles show AgentAccount;
import '../../platform/page.dart' show watchPageVisibility;
import '../../theme/theme.dart';
import '../../ui/agent_pages.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/option_menu.dart' show DangerButton;
import '../../ui/sheet.dart';
import '../../ui/ui_scale.dart';
import 'account_switch.dart';
import 'agent_scope.dart';
import 'settings.dart' show SettingsLevel;

/// 獨立設定檔目錄模式下，跨設定頁關閉／重開保存最近一次開啟終端登入的目標帳號 ID（僅存記憶體，不寫持久儲存）。
final Map<String, String> _pendingTerminalLoginTargets = <String, String>{};

String _pendingLoginTargetKey(String? server, String cliId) => '${server ?? 'local'}::$cliId';

void _recordPendingTerminalLogin(String? server, String cliId, String accountId) {
  _pendingTerminalLoginTargets[_pendingLoginTargetKey(server, cliId)] = accountId;
  markPendingTerminalAccountAdd(server, cliId);
}

String? _currentPendingTerminalLoginTarget(String? server, String cliId) {
  final key = _pendingLoginTargetKey(server, cliId);
  if (!hasPendingTerminalAccountAdd(server, cliId)) {
    _pendingTerminalLoginTargets.remove(key);
    return null;
  }
  return _pendingTerminalLoginTargets[key];
}

void _clearPendingTerminalLogin(String? server, String cliId) {
  _pendingTerminalLoginTargets.remove(_pendingLoginTargetKey(server, cliId));
  clearPendingTerminalAccountAdd(server, cliId);
}

/// CLI 設定總覽頁內的官方登入帳號管理區塊。
class AgentAccountsSection extends StatefulWidget {
  const AgentAccountsSection({super.key, required this.scope});

  final AgentScope scope;

  @override
  State<AgentAccountsSection> createState() => _AgentAccountsSectionState();
}

class _AgentAccountsSectionState extends State<AgentAccountsSection> with WidgetsBindingObserver {
  AgentScope get scope => widget.scope;
  AgentAccountsApi get _api => AgentAccountsApi(scope.api, scope.id);

  /// 任何帳號寫入操作（收錄、開終端新增、切換、改名、刪除、解除鎖定）進行中時停用其他操作。
  var _actionBusy = false;
  String? _switchingId;
  String? _error;
  String? _notice;

  /// 從終端登入返回且偵測到未收錄新帳號時強調提示文案。
  var _detectedNewLogin = false;

  /// 同身分既有帳號或剛收錄帳號 ID，用於在帳號清單中醒目標出。
  String? _highlightedAccountId;
  var _highlightedExisting = false;

  /// `POST /agents/{id}/account-switches` 的即時切換與各會話重連進度。
  AccountSwitchRun? _switchRun;

  void Function()? _stopVisibility;
  var _wasLoadingAccounts = false;

  bool get _busy => _actionBusy || (_switchRun?.sending ?? false);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    scope.addListener(_onScopeChanged);
    _stopVisibility = watchPageVisibility((visible) {
      if (visible) unawaited(_reloadOnReturn());
    });
    _wasLoadingAccounts = scope.accountsLoading;
    _schedulePendingReturnCheck();
    if (scope.switchesAccounts && scope.accountSwitch != null) {
      final run = _newSwitchRun();
      _switchRun = run;
      unawaited(run.resume(scope.accountSwitch!));
    }
  }

  void _schedulePendingReturnCheck() {
    if (!scope.supportsAccounts || !hasPendingTerminalAccountAdd(scope.server, scope.id)) return;
    // 延後至本幀結束再重讀或檢查，避免 initState／didUpdateWidget 內同步觸發 notifyListeners 造成 build 期間重建例外。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !scope.supportsAccounts || !hasPendingTerminalAccountAdd(scope.server, scope.id)) return;
      if (scope.accounts != null && !scope.accountsLoading) {
        unawaited(_reloadOnReturn());
      }
    });
  }

  @override
  void didUpdateWidget(covariant AgentAccountsSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.scope != widget.scope) {
      oldWidget.scope.removeListener(_onScopeChanged);
      widget.scope.addListener(_onScopeChanged);
      _wasLoadingAccounts = scope.accountsLoading;
      _detectedNewLogin = false;
      _highlightedAccountId = null;
      _highlightedExisting = false;
      _notice = null;
      _schedulePendingReturnCheck();
    }
  }

  @override
  void dispose() {
    _dropSwitchRun();
    scope.removeListener(_onScopeChanged);
    _stopVisibility?.call();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_reloadOnReturn());
    }
  }

  void _onScopeChanged() {
    if (!mounted) return;
    final loading = scope.accountsLoading;
    final state = scope.accounts;
    if ((_wasLoadingAccounts && !loading) || (state != null && !loading)) {
      if (state != null) _inspectPendingTerminalAdd(state);
    }
    _wasLoadingAccounts = loading;
  }

  Future<void> _reloadOnReturn() async {
    if (!mounted || !scope.supportsAccounts || _busy) return;
    await scope.loadAccounts();
    if (mounted && scope.accounts != null) {
      _inspectPendingTerminalAdd(scope.accounts!);
    }
  }

  /// 使用者從「新增账号」或「重新登录」的終端會話回到帳號頁後，檢查最新清單狀態。
  void _inspectPendingTerminalAdd(AgentAccountsState state) {
    if (!hasPendingTerminalAccountAdd(scope.server, scope.id)) return;
    if (state.isProfileMode) {
      final targetId = _currentPendingTerminalLoginTarget(scope.server, scope.id);
      if (targetId != null) {
        final target = state.accounts.where((item) => item.id == targetId).firstOrNull;
        if (target == null) {
          _clearPendingTerminalLogin(scope.server, scope.id);
          setState(() {});
          return;
        }
        if (target.isParked || target.active) {
          _clearPendingTerminalLogin(scope.server, scope.id);
          setState(() {
            _highlightedAccountId = target.id;
            _highlightedExisting = false;
            _notice = target.active ? '账号「${target.name}」已完成登录。' : '账号「${target.name}」已完成登录，现在可以切换使用。';
          });
        }
        return;
      }
      if (state.accounts.isNotEmpty && !state.accounts.any((item) => item.canLaunchLogin)) {
        _clearPendingTerminalLogin(scope.server, scope.id);
        setState(() {});
      }
      return;
    }
    if (state.locked) return;
    if (state.slot.loggedIn && state.slot.needsCapture) {
      clearPendingTerminalAccountAdd(scope.server, scope.id);
      setState(() {
        _detectedNewLogin = true;
        _highlightedAccountId = null;
        _highlightedExisting = false;
        _notice = null;
      });
      return;
    }
    if (state.slot.loggedIn && !state.slot.needsCapture && state.slot.identityStatus == 'matched') {
      clearPendingTerminalAccountAdd(scope.server, scope.id);
      final matched = state.accounts.where((item) => item.id == state.activeAccountId || item.active).firstOrNull;
      setState(() {
        _detectedNewLogin = false;
        _highlightedAccountId = matched?.id;
        _highlightedExisting = true;
        _notice = matched != null ? '此账号已收录（对应已有账号「${matched.name}」）。' : '此账号已收录。';
      });
    }
  }

  String _errText(Object error) => error is ApiError ? error.message.trim() : '$error';

  AccountSwitchRun _newSwitchRun({String? accountName}) => AccountSwitchRun(
    api: AccountApi(scope.api, scope.id),
    space: scope.space,
    agentId: scope.id,
    accountName: accountName,
    showDefaultProfile: false,
    onOperation: (operation) => scope.accountSwitch = operation,
    onMissing: () {
      if (mounted) _closeSwitchRun();
    },
    onSwitched: () {
      unawaited(scope.loadAccounts());
      unawaited(scope.loadStatus());
    },
  )..addListener(_onSwitchRunChanged);

  void _onSwitchRunChanged() {
    if (!mounted) return;
    if (!(_switchRun?.sending ?? false) && _switchingId != null) {
      _switchingId = null;
    }
    setState(() {});
  }

  void _dropSwitchRun() {
    _switchRun?.removeListener(_onSwitchRunChanged);
    _switchRun?.dispose();
    _switchRun = null;
  }

  void _closeSwitchRun() {
    scope.accountSwitch = null;
    setState(_dropSwitchRun);
  }

  Future<void> _refresh() async {
    if (_busy) return;
    setState(() {
      _error = null;
      _notice = null;
    });
    await scope.loadAccounts();
    if (mounted && scope.accounts != null) {
      _inspectPendingTerminalAdd(scope.accounts!);
    }
  }

  /// 收錄目前本機登入；回傳是否成功收錄（供「新增账号」前置收錄複用）。
  Future<bool> _captureCurrent(AgentAccountsState state, {String? title, String? description}) async {
    if (_busy) return false;
    if (!await ensureAccountRiskAcknowledged(context, scope) || !mounted) return false;
    final name = await _showNameSheet(
      context,
      title: title ?? '收录当前登录',
      description: description ?? '为本机当前已登录的 ${scope.name} 账号命名。收录仅保存本机登录信息，不会显示或导出令牌原文。',
      initial: suggestAccountName(state.accounts),
      confirmLabel: '确认收录',
    );
    if (name == null || !mounted) return false;
    setState(() {
      _actionBusy = true;
      _error = null;
      _notice = null;
    });
    try {
      final result = await _api.capture(name);
      await scope.loadAccounts();
      unawaited(scope.loadStatus());
      if (mounted) {
        setState(() {
          _detectedNewLogin = false;
          _highlightedAccountId = result.account.id;
          _highlightedExisting = !result.created;
          _notice = result.created ? '已收录当前登录为「${result.account.name}」。' : '此账号已收录（对应已有账号「${result.account.name}」）。';
        });
      }
      return true;
    } on Object catch (error) {
      if (mounted) setState(() => _error = _errText(error));
      return false;
    } finally {
      if (mounted) setState(() => _actionBusy = false);
    }
  }

  /// 決定開啟登入終端所使用的工作目錄專案 ID：優先目前／既有專案，無專案時取家目錄並建立專案。
  Future<String> _resolveTerminalProjectId() async {
    final space = scope.space;
    if (space == null) throw StateError('无法连接当前服务器工作区');
    final projects = space.projects;
    if (projects.isNotEmpty) {
      final lastSessionId = scope.controller.prefs.lastSession;
      final activeProjectId = lastSessionId == null
          ? null
          : space.sessions.where((item) => item.id == lastSessionId).firstOrNull?.projectId;
      if (activeProjectId != null && projects.any((item) => item.id == activeProjectId)) {
        return activeProjectId;
      }
      final preferred = scope.controller.prefs.lastProject;
      if (preferred != null && projects.any((item) => item.id == preferred)) {
        return preferred;
      }
      return projects.first.id;
    }
    final listing = await scope.api.get<Map<String, dynamic>>('/fs/list');
    final home = listing['path'] is String ? (listing['path'] as String).trim() : '';
    if (home.isEmpty) throw StateError('未找到可用的工作目录，请先在首页添加项目目录');
    final parts = home.split(RegExp(r'[/\\]+')).where((part) => part.isNotEmpty).toList();
    final name = parts.isEmpty ? '主目录' : parts.last;
    final created = await space.createProject(name: name, path: home);
    return created.id;
  }

  /// 依後端回傳的 `login.args` 與 `login.env` 開啟終端會話完成官方登入（不覆寫預設目錄）。
  Future<void> _launchTerminalLogin(
    AgentAccount account,
    AgentAccountLoginLaunch launch, {
    required String title,
  }) async {
    final space = scope.space;
    if (space == null) throw StateError('无法连接当前服务器工作区');
    final projectId = await _resolveTerminalProjectId();
    final args = accountLoginShellArgsFromLaunch(scope.id, launch, executable: scope.agent.executable);
    final session = await space.createSession(
      projectId: projectId,
      agent: 'shell',
      args: args,
      extra: {'title': title},
    );
    _recordPendingTerminalLogin(scope.server, scope.id, account.id);
    if (!mounted) return;
    final openSession = scope.controller.onOpenSession;
    if (openSession != null) {
      final close = SettingsLevel.of(context)?.onClose;
      if (close != null) {
        close();
      } else {
        Navigator.of(context).maybePop();
      }
      openSession(session);
    } else {
      setState(() {
        _notice = '已在新终端中运行登录命令，完成登录后请返回此页面点击「刷新」。';
      });
    }
  }

  /// 獨立設定檔目錄模式的新增帳號流程：
  /// 1. 確認風險說明，並請使用者為新帳號命名；
  /// 2. 呼叫 `POST /agents/{id}/accounts` 建立獨立設定檔目錄並取得 `login.args` 與 `login.env`；
  /// 3. 開啟 Tap-Code 終端以 `env ... <agy> acp --gemini-dir <profile> --login` 完成官方登入。
  Future<void> _addProfileAccount(AgentAccountsState state) async {
    if (_busy || state.locked) return;
    if (!await ensureAccountRiskAcknowledged(context, scope) || !mounted) return;
    final name = await _showNameSheet(
      context,
      title: '新增账号',
      description: '将为该账号创建独立配置目录，不会修改默认配置目录中的登录。创建后将打开终端运行官方登录命令。',
      initial: suggestAccountName(state.accounts),
      confirmLabel: '创建并前往登录',
    );
    if (name == null || !mounted) return;

    setState(() {
      _actionBusy = true;
      _error = null;
      _notice = null;
    });
    try {
      final created = await _api.create(name);
      await scope.loadAccounts();
      if (!mounted) return;
      await _launchTerminalLogin(created.account, created.login, title: '登录 ${scope.name} 账号「${created.account.name}」');
    } on Object catch (error) {
      if (mounted) setState(() => _error = _errText(error));
    } finally {
      if (mounted) setState(() => _actionBusy = false);
    }
  }

  /// 為待登入、需重新登入或已登出的既有帳號呼叫 `POST /accounts/{id}/login` 並開啟終端完成官方登入。
  Future<void> _loginExistingAccount(AgentAccount account) async {
    if (_busy) return;
    if (!await ensureAccountRiskAcknowledged(context, scope) || !mounted) return;
    setState(() {
      _actionBusy = true;
      _error = null;
      _notice = null;
    });
    try {
      final prepared = await _api.prepareLogin(account.id);
      await scope.loadAccounts();
      if (!mounted) return;
      await _launchTerminalLogin(
        prepared.account,
        prepared.login,
        title: '登录 ${scope.name} 账号「${prepared.account.name}」',
      );
    } on Object catch (error) {
      if (mounted) setState(() => _error = _errText(error));
    } finally {
      if (mounted) setState(() => _actionBusy = false);
    }
  }

  /// 使用者確認後清理舊版 `login.pack`、備份目錄與未完成切換記錄。
  Future<void> _cleanupLegacy() async {
    if (_busy) return;
    final ok = await showSheet<bool>(
      context,
      title: '清理旧版账号文件',
      builder: (_) => const _ConfirmSheet(
        description: '将安全删除旧版加密登录包、备份目录以及未完成的旧版切换记录，不会影响独立配置目录中的登录。此操作无法撤销。',
        confirmLabel: '确认清理',
        danger: true,
        armKey: 'accounts:cleanup-legacy',
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      _actionBusy = true;
      _error = null;
      _notice = null;
    });
    try {
      final next = await _api.cleanupLegacy();
      scope.setAccounts(next);
      if (mounted) setState(() => _notice = '已清理旧版账号文件与记录。');
    } on Object catch (error) {
      if (mounted) setState(() => _error = _errText(error));
    } finally {
      if (mounted) setState(() => _actionBusy = false);
    }
  }

  /// 新增帳號入口：獨立設定檔目錄後端走 `POST /accounts`；舊版後端維持相容流程。
  Future<void> _addAccount(AgentAccountsState state) async {
    if (state.isProfileMode || scope.supportsAccountProfiles) {
      return _addProfileAccount(state);
    }
    if (_busy || state.locked) return;
    if (!await ensureAccountRiskAcknowledged(context, scope) || !mounted) return;
    final needCapture = state.slot.loggedIn && state.slot.needsCapture;
    final confirmed = await showSheet<bool>(
      context,
      title: '新增账号',
      builder: (_) => _AddAccountConfirmSheet(
        cliName: scope.name,
        command: accountLoginCommandText(scope.id),
        needCaptureFirst: needCapture,
      ),
    );
    if (confirmed != true || !mounted) return;

    if (needCapture) {
      final captured = await _captureCurrent(
        state,
        title: '先收录当前登录',
        description: '继续前请先为本机当前的 ${scope.name} 登录命名并保存，以便之后随时切换回来。',
      );
      if (!captured || !mounted) return;
    }

    setState(() {
      _actionBusy = true;
      _error = null;
      _notice = null;
    });
    try {
      final space = scope.space;
      if (space == null) throw StateError('无法连接当前服务器工作区');
      final projectId = await _resolveTerminalProjectId();
      final args = accountLoginShellArgs(scope.id, executable: scope.agent.executable);
      final session = await space.createSession(
        projectId: projectId,
        agent: 'shell',
        args: args,
        extra: {'title': '登录新的 ${scope.name} 账号'},
      );
      markPendingTerminalAccountAdd(scope.server, scope.id);
      if (!mounted) return;
      final openSession = scope.controller.onOpenSession;
      if (openSession != null) {
        final close = SettingsLevel.of(context)?.onClose;
        if (close != null) {
          close();
        } else {
          Navigator.of(context).maybePop();
        }
        openSession(session);
      } else {
        setState(() {
          _notice = '已在新终端中运行登录命令，完成登录后请返回此页面收录新账号。';
        });
      }
    } on Object catch (error) {
      if (mounted) setState(() => _error = _errText(error));
    } finally {
      if (mounted) setState(() => _actionBusy = false);
    }
  }

  Future<void> _switchAccount(AgentAccountsState state, AgentAccount account) async {
    if (_busy || !account.isParked || state.locked) return;
    if (!await ensureAccountRiskAcknowledged(context, scope) || !mounted) return;
    final profileMode = state.isProfileMode || scope.supportsAccountProfiles;
    final needCapture = !profileMode && state.slot.loggedIn && state.slot.needsCapture;
    final confirmed = await showSheet<({bool ok, String? captureName})>(
      context,
      title: '切换到「${account.name}」',
      builder: (_) => _SwitchConfirmSheet(
        cliName: scope.name,
        targetName: account.name,
        needCapture: needCapture,
        isProfileMode: profileMode,
        defaultCaptureName: needCapture ? suggestAccountName(state.accounts) : null,
      ),
    );
    if (confirmed == null || !confirmed.ok || !mounted) return;

    // 支援非同步切換接口：有會話執行中亦可立即切換，並顯示各會話重新連線狀態與外部重啟提示。
    if (scope.switchesAccounts) {
      _dropSwitchRun();
      final run = _newSwitchRun(accountName: account.name);
      setState(() {
        _switchRun = run;
        _switchingId = account.id;
        _error = null;
        _notice = null;
        _highlightedAccountId = null;
        _highlightedExisting = false;
      });
      scope.accountSwitch = null;
      await run.startForAccount(account.id, captureName: confirmed.captureName);
      if (mounted) setState(() => _switchingId = null);
      return;
    }

    // 相容舊後端（僅帶 capabilities.agentAccounts、尚未提供 /account-switches）。
    setState(() {
      _actionBusy = true;
      _switchingId = account.id;
      _error = null;
      _notice = null;
    });
    try {
      await _api.switchTo(account.id, captureName: confirmed.captureName);
      await scope.loadAccounts();
      unawaited(scope.loadStatus());
      if (mounted) {
        setState(() => _notice = '已切换到「${account.name}」，本机后续启动的 ${scope.name} 会话将使用该登录。');
      }
    } on Object catch (error) {
      if (mounted) setState(() => _error = _errText(error));
    } finally {
      if (mounted) {
        setState(() {
          _actionBusy = false;
          _switchingId = null;
        });
      }
    }
  }

  Future<void> _renameAccount(AgentAccount account) async {
    if (_busy) return;
    final nextName = await _showNameSheet(
      context,
      title: '更改账号名称',
      description: '仅修改在 Tap-Code 中显示的账号名称，不影响本机登录文件。',
      initial: account.name,
      confirmLabel: '保存名称',
    );
    if (nextName == null || nextName == account.name || !mounted) return;
    setState(() {
      _actionBusy = true;
      _error = null;
      _notice = null;
    });
    try {
      final updated = await _api.rename(account.id, nextName);
      await scope.loadAccounts();
      if (mounted) setState(() => _notice = '已更名为「${updated.name}」。');
    } on Object catch (error) {
      if (mounted) setState(() => _error = _errText(error));
    } finally {
      if (mounted) setState(() => _actionBusy = false);
    }
  }

  Future<void> _deleteAccount(AgentAccountsState state, AgentAccount account) async {
    if (_busy || !account.removable || account.id == state.activeAccountId) return;
    final profileMode = state.isProfileMode || scope.supportsAccountProfiles;
    final ok = await showSheet<bool>(
      context,
      title: '删除账号「${account.name}」',
      builder: (_) => _ConfirmSheet(
        description: profileMode
            ? '仅删除本机保存的独立配置目录与账号记录，不会删除共享对话记录，也不会注销该官方账号。此操作无法撤销。'
            : '仅删除本机保存的登录记录，不会注销该官方账号。此操作无法撤销。',
        confirmLabel: '确认删除',
        danger: true,
        armKey: 'delete:${account.id}',
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      _actionBusy = true;
      _error = null;
      _notice = null;
    });
    try {
      await _api.remove(account.id);
      await scope.loadAccounts();
      if (mounted) setState(() => _notice = '已删除本机保存的账号「${account.name}」。');
    } on Object catch (error) {
      if (mounted) setState(() => _error = _errText(error));
    } finally {
      if (mounted) setState(() => _actionBusy = false);
    }
  }

  Future<void> _resolveManual(AgentAccountsState state, ManualResolveAction action) async {
    if (_busy) return;
    if (action == ManualResolveAction.capture || action == ManualResolveAction.replace) {
      if (!await ensureAccountRiskAcknowledged(context, scope) || !mounted) return;
    }
    Future<AgentAccountsState> Function()? run;
    var successText = '已解除切换锁定。';
    switch (action) {
      case ManualResolveAction.bind:
        final picked = await showSheet<AgentAccount>(
          context,
          title: '绑定到已有账号',
          builder: (_) => _PickAccountSheet(
            description: '确认本机当前登录属于所选已有账号，系统仅更新记录并解除锁定，不会覆盖本机登录文件。',
            accounts: state.accounts,
            confirmLabel: '确认绑定',
          ),
        );
        if (picked == null || !mounted) return;
        run = () => _api.resolveBind(picked.id);
        successText = '已将当前登录绑定到「${picked.name}」并解除锁定。';
      case ManualResolveAction.capture:
        final name = await _showNameSheet(
          context,
          title: '收录当前登录为新账号',
          description: '将本机当前有效登录收录为新账号并解除切换锁定，不会覆盖本机登录文件。',
          initial: suggestAccountName(state.accounts),
          confirmLabel: '确认收录并解除',
        );
        if (name == null || !mounted) return;
        run = () => _api.resolveCapture(name);
        successText = '已收录为「$name」并解除锁定。';
      case ManualResolveAction.empty:
        final ok = await showSheet<bool>(
          context,
          title: '确认本机已登出',
          builder: (_) => const _ConfirmSheet(description: '确认本机当前已退出登录，解除切换锁定，不会写入或覆盖本机文件。', confirmLabel: '确认解除锁定'),
        );
        if (ok != true || !mounted) return;
        run = _api.resolveEmpty;
        successText = '已确认本机未登录并解除锁定。';
      case ManualResolveAction.replace:
        final picked = await showSheet<AgentAccount>(
          context,
          title: '改用已有账号恢复登录',
          builder: (_) => _PickAccountSheet(
            description: '本机登录文件已损坏。系统会先对损坏文件进行加密备份后再移除，并改写入所选账号的保存登录。',
            accounts: state.parkedAccounts,
            confirmLabel: '确认替换并解除',
          ),
        );
        if (picked == null || !mounted) return;
        run = () => _api.resolveReplace(picked.id);
        successText = '已改用「${picked.name}」恢复本机登录并解除锁定。';
      case ManualResolveAction.discard:
        final ok = await showSheet<bool>(
          context,
          title: '清除损坏的登录文件',
          builder: (_) => const _ConfirmSheet(
            description: '将对当前损坏的本机登录文件进行加密备份后移除，并退回未登录状态。不会注销任何官方账号。',
            confirmLabel: '确认清除',
            danger: true,
            armKey: 'resolve:discard',
          ),
        );
        if (ok != true || !mounted) return;
        run = _api.resolveDiscard;
        successText = '已清除损坏的登录文件并解除锁定。';
    }
    setState(() {
      _actionBusy = true;
      _error = null;
      _notice = null;
    });
    try {
      final next = await run();
      scope.setAccounts(next);
      unawaited(scope.loadStatus());
      if (mounted) setState(() => _notice = successText);
    } on Object catch (error) {
      if (mounted) setState(() => _error = _errText(error));
    } finally {
      if (mounted) setState(() => _actionBusy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!scope.supportsAccounts) return const SizedBox.shrink();
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final state = scope.accounts;
    final loading = scope.accountsLoading && state == null;
    final loadError = scope.accountsError;
    final name = scope.name;
    final switchRun = _switchRun;

    final profileMode = (state?.isProfileMode ?? false) || scope.supportsAccountProfiles;

    return Padding(
      padding: EdgeInsets.only(top: 22 * k),
      child: SettingsSection(
        title: '登录账号',
        card: false,
        note: DocNote(
          profileMode
              ? '每个账号使用独立配置目录，不再读取或保管登录令牌；切换账号仅影响 Tap-Code 启动与重新连接的 $name 会话，不影响外部终端。'
              : '一个 CLI 在本机仅有一个生效中的官方登录。切换账号会替换本机所有 $name 会话使用的登录；此处仅显示账号名称与状态，不展示令牌或登录文件内容。',
        ),
        children: [
          if (scope.requiresAccountRiskAck)
            Padding(
              padding: EdgeInsets.only(bottom: 10 * k),
              child: AccountRiskNoticeBanner(cliId: scope.id),
            ),
          if (_error case final err?)
            Padding(
              padding: EdgeInsets.only(bottom: 10 * k),
              child: FormError(err),
            ),
          if (_notice case final msg?)
            Padding(
              padding: EdgeInsets.only(bottom: 10 * k),
              child: Semantics(
                liveRegion: true,
                child: Container(
                  padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
                  decoration: BoxDecoration(
                    color: c.brandSoft,
                    border: Border.all(color: mix(c.brand, 0.35, c.border), width: k),
                    borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                  ),
                  child: Row(
                    spacing: 6 * k,
                    children: [
                      TapIconView(TapIcon.circleCheck, size: 14 * k, color: c.brand),
                      Expanded(
                        child: Text(msg, style: TapText.sans(11.6071, height: 17.4107, color: c.fg)),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          if (switchRun != null)
            Padding(
              padding: EdgeInsets.only(bottom: 10 * k),
              child: ListenableBuilder(
                listenable: switchRun,
                builder: (_, _) => AccountSwitchPanel(
                  run: switchRun,
                  scope: scope,
                  accounts: [
                    for (final item in state?.accounts ?? const <AgentAccount>[])
                      profiles.AgentAccount(id: item.id, name: item.name, status: item.status, active: item.active),
                  ],
                  onClose: switchRun.sending ? null : _closeSwitchRun,
                ),
              ),
            ),
          if (loading)
            SettingsCard(
              children: [
                Padding(
                  padding: EdgeInsets.symmetric(vertical: 14 * k, horizontal: setX * k),
                  child: const DocLoading('正在读取登录账号…'),
                ),
              ],
            )
          else if (state == null)
            SettingsCard(
              children: [
                Padding(
                  padding: EdgeInsets.all(14 * k),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 10 * k,
                    children: [
                      FormError(loadError ?? '无法读取登录账号列表'),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TapButton(label: '重新读取', small: true, onPressed: _busy ? null : _refresh),
                      ),
                    ],
                  ),
                ),
              ],
            )
          else
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 10 * k,
              children: [
                if (state.needsManual) _buildManualCard(context, state),
                if (state.isInFlightLock) _buildInFlightCard(context),
                if (state.isProfileMode && (state.hasLegacyFiles || state.migrationNotice != null))
                  _buildMigrationCard(context, state),
                _buildAddAccountBar(context, state),
                if (!state.locked && state.slot.loggedIn && state.slot.needsCapture) _buildCaptureCard(context, state),
                if (!state.locked && state.slot.isCorrupted) _buildCorruptCard(context, state),
                if (!state.locked && !state.slot.loggedIn && !state.slot.isCorrupted && state.accounts.isEmpty)
                  _buildEmptyCard(context),
                if (state.accounts.isNotEmpty) ...[
                  Padding(
                    padding: EdgeInsets.symmetric(horizontal: 2 * k),
                    child: Row(
                      spacing: 8 * k,
                      children: [
                        Expanded(
                          child: Text(
                            '已保存账号（${state.accounts.length}）· ${slotStatusSummary(state.slot)}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg),
                          ),
                        ),
                        TapTextButton(
                          label: scope.accountsLoading ? '刷新中…' : '刷新',
                          onPressed: _busy || scope.accountsLoading ? null : _refresh,
                        ),
                      ],
                    ),
                  ),
                  for (final account in state.accounts) _buildAccountCard(context, state, account),
                ],
              ],
            ),
        ],
      ),
    );
  }

  Widget _buildMigrationCard(BuildContext context, AgentAccountsState state) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final notice = state.migrationNotice ?? '检测到旧版账号保管库残留文件，确认无需保留后可安全清理。';
    return Semantics(
      container: true,
      child: Container(
        key: const ValueKey('account-migration-card'),
        padding: EdgeInsets.all(14 * k),
        decoration: BoxDecoration(
          color: c.warning.withValues(alpha: 0.08),
          border: Border.all(color: c.warning.withValues(alpha: 0.45), width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8 * k,
          children: [
            Row(
              spacing: 6 * k,
              children: [
                TapIconView(TapIcon.circleAlert, size: 15 * k, color: c.warning),
                Expanded(
                  child: Text(
                    '旧版账号迁移提示',
                    style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w600, color: c.warning),
                  ),
                ),
              ],
            ),
            Text(notice, style: TapText.sans(11.6071, height: 17.4107, color: c.fg)),
            if (state.hasLegacyFiles)
              Wrap(
                spacing: 8 * k,
                runSpacing: 6 * k,
                children: [
                  TapButton(
                    label: '清理旧版文件',
                    small: true,
                    quietDanger: true,
                    onPressed: _busy ? null : () => unawaited(_cleanupLegacy()),
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildAddAccountBar(BuildContext context, AgentAccountsState state) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final pendingReturn = hasPendingTerminalAccountAdd(scope.server, scope.id);
    final profileMode = state.isProfileMode || scope.supportsAccountProfiles;
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 14 * k, vertical: 12 * k),
      decoration: BoxDecoration(
        color: c.panelBg,
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
      ),
      child: Wrap(
        spacing: 10 * k,
        runSpacing: 6 * k,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          TapButton(
            label: '新增账号',
            small: true,
            primary: !state.locked && state.accounts.isEmpty && !state.slot.needsCapture,
            onPressed: _busy || state.locked ? null : () => unawaited(_addAccount(state)),
          ),
          Text(
            profileMode
                ? (pendingReturn ? '如已在终端完成登录，请点击「刷新」查看账号登录状态。' : '为新账号创建独立配置目录并在终端完成官方登录，不影响当前默认登录。')
                : (pendingReturn ? '如已在终端完成登录，请点击「刷新」以检测并收录新账号。' : '在终端中登录另一个 ${scope.id} 账号，登录后返回此页面收录。'),
            style: TapText.sans(11.4, height: 17.0, color: c.mutedFg),
          ),
          if (pendingReturn && state.accounts.isEmpty && !state.slot.needsCapture)
            TapButton(label: '刷新', small: true, onPressed: _busy ? null : _refresh),
        ],
      ),
    );
  }

  Widget _buildManualCard(BuildContext context, AgentAccountsState state) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final actions = availableManualActions(state);
    String labelOf(ManualResolveAction action) => switch (action) {
      ManualResolveAction.bind => '绑定到已有账号',
      ManualResolveAction.capture => '收录为新账号',
      ManualResolveAction.empty => '确认本机已登出',
      ManualResolveAction.replace => '改用已有账号',
      ManualResolveAction.discard => '清除损坏文件',
    };

    return Semantics(
      container: true,
      liveRegion: true,
      child: Container(
        padding: EdgeInsets.all(14 * k),
        decoration: BoxDecoration(
          color: c.warning.withValues(alpha: 0.08),
          border: Border.all(color: c.warning.withValues(alpha: 0.45), width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8 * k,
          children: [
            Row(
              spacing: 6 * k,
              children: [
                TapIconView(TapIcon.circleAlert, size: 15 * k, color: c.warning),
                Expanded(
                  child: Text(
                    '账号切换需要人工确认',
                    style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w600, color: c.warning),
                  ),
                ),
              ],
            ),
            Text(formatManualLockReason(state.lockReason), style: TapText.sans(11.6071, height: 17.4107, color: c.fg)),
            if (state.slot.error case final slotErr? when slotErr.isNotEmpty)
              Text('本机槽位诊断：$slotErr', style: TapText.sans(11.1429, height: 16.7143, color: c.fg2)),
            Text(
              state.slot.isCorrupted
                  ? '检测到本机登录文件损坏，可选择「改用已有账号」或「清除损坏文件」（处理前均会加密备份损坏文件）。'
                  : '以下操作仅同步记录并解除锁定，不会覆盖本机登录文件。',
              style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg),
            ),
            if (actions.isNotEmpty)
              Wrap(
                spacing: 8 * k,
                runSpacing: 6 * k,
                children: [
                  for (final action in actions)
                    TapButton(
                      label: labelOf(action),
                      small: true,
                      primary:
                          action == ManualResolveAction.bind ||
                          action == ManualResolveAction.replace ||
                          action == ManualResolveAction.empty ||
                          (action == ManualResolveAction.capture && !actions.contains(ManualResolveAction.bind)),
                      quietDanger: action == ManualResolveAction.discard,
                      onPressed: _busy ? null : () => unawaited(_resolveManual(state, action)),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildInFlightCard(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.all(14 * k),
      decoration: BoxDecoration(
        color: c.panelBg,
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
      ),
      child: Row(
        spacing: 10 * k,
        children: [
          Spinner(size: 14 * k, color: c.brand),
          Expanded(
            child: Text('存在未完成的账号切换交易，请稍候刷新。', style: TapText.sans(11.6071, height: 17.4107, color: c.fg2)),
          ),
          TapButton(label: '刷新', small: true, onPressed: _busy ? null : _refresh),
        ],
      ),
    );
  }

  Widget _buildCaptureCard(BuildContext context, AgentAccountsState state) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final firstTime = state.accounts.isEmpty && !_detectedNewLogin;
    final title = _detectedNewLogin || state.accounts.isNotEmpty ? '检测到新的登录，请命名并收录' : '本机已登录，尚未收录为账号';
    return Container(
      padding: EdgeInsets.all(14 * k),
      decoration: BoxDecoration(
        color: c.brandSoft,
        border: Border.all(color: mix(c.brand, 0.35, c.border), width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8 * k,
        children: [
          Text(
            title,
            style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w600, color: c.fg),
          ),
          Text(
            firstTime ? '将当前本机登录收录并命名后，即可与后续保存的其他登录安全切换。' : '当前本机登录尚未与已有账号关联，请为其命名并收录，以便后续随时切换。',
            style: TapText.sans(11.6071, height: 17.4107, color: c.fg2),
          ),
          Wrap(
            spacing: 8 * k,
            runSpacing: 6 * k,
            children: [
              TapButton(
                label: '收录当前登录',
                small: true,
                primary: true,
                busy: _actionBusy && _switchingId == null,
                onPressed: _busy ? null : () => unawaited(_captureCurrent(state)),
              ),
              TapButton(label: '刷新', small: true, onPressed: _busy ? null : _refresh),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildCorruptCard(BuildContext context, AgentAccountsState state) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.all(14 * k),
      decoration: BoxDecoration(
        color: c.warning.withValues(alpha: 0.08),
        border: Border.all(color: c.warning.withValues(alpha: 0.45), width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8 * k,
        children: [
          Text(
            '本机登录文件异常',
            style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w600, color: c.warning),
          ),
          Text(
            state.slot.error ?? '无法解析当前本机登录文件，请在终端重新登录后刷新。',
            style: TapText.sans(11.6071, height: 17.4107, color: c.fg2),
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: TapButton(label: '刷新', small: true, onPressed: _busy ? null : _refresh),
          ),
        ],
      ),
    );
  }

  Widget _buildEmptyCard(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.all(14 * k),
      decoration: BoxDecoration(
        color: c.panelBg,
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8 * k,
        children: [
          Text(
            '尚未检测到已登录的账号',
            style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w600, color: c.fg),
          ),
          Text(
            '可点击上方「新增账号」在终端完成 ${scope.name} 登录，或在本机终端登录后点击刷新并收录。未登录时不会创建空账号。',
            style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg),
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: TapButton(label: '刷新', small: true, onPressed: _busy ? null : _refresh),
          ),
        ],
      ),
    );
  }

  Widget _buildAccountCard(BuildContext context, AgentAccountsState state, AgentAccount account) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final switchingThis = _switchingId == account.id;
    final profileMode = state.isProfileMode || scope.supportsAccountProfiles;
    final badgeLabel = accountStatusLabel(account);
    final isWarningStatus = account.isLeasing || account.isNeedsRelogin || account.isNeedsConfirm;
    final (badgeBg, badgeFg) = account.active && !account.isNeedsConfirm
        ? (c.brandSoft, c.brand)
        : isWarningStatus
        ? (c.warning.withValues(alpha: 0.14), c.warning)
        : (c.muted, (account.isLoggedOut || account.isNeedsLogin) ? c.mutedFg : c.fg2);
    final timeText = formatAccountTime(account.lastSeenAt > 0 ? account.lastSeenAt : account.updatedAt);
    final isExistingHighlight = _highlightedAccountId == account.id && _highlightedExisting;
    final isRecentHighlight = _highlightedAccountId == account.id;
    final canRemove = account.removable && account.id != state.activeAccountId;

    return Container(
      key: ValueKey('account:${account.id}'),
      padding: EdgeInsets.fromLTRB(14 * k, 12 * k, 14 * k, 10 * k),
      decoration: BoxDecoration(
        color: isExistingHighlight ? c.brandSoft : c.panelBg,
        border: Border.all(
          color: (account.active || isRecentHighlight) ? mix(c.brand, 0.55, c.border) : c.border,
          width: (isExistingHighlight ? 1.5 : 1.0) * k,
        ),
        borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
      ).shadowed(TapTheme.of(context).shadows.cardShadow, TapTheme.of(context).shadows.cardInset, scale: k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          Row(
            spacing: 8 * k,
            children: [
              Expanded(
                child: Text(
                  account.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(13.0, height: 19.5, weight: FontWeight.w600, color: c.fg),
                ),
              ),
              if (isExistingHighlight)
                Container(
                  key: ValueKey('account-existing:${account.id}'),
                  padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: 1 * k),
                  decoration: BoxDecoration(
                    color: c.bg,
                    border: Border.all(color: mix(c.brand, 0.45, c.border), width: k),
                    borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                  ),
                  child: Text(
                    '此账号已收录',
                    style: TapText.sans(10.2143, height: 16.0, weight: FontWeight.w600, color: c.brand),
                  ),
                ),
              if (profileMode && account.isDefaultProfile)
                Container(
                  padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: 1 * k),
                  decoration: BoxDecoration(
                    color: c.panelBg,
                    border: Border.all(color: c.border, width: k),
                    borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                  ),
                  child: Text(
                    '默认目录',
                    style: TapText.sans(10.2143, height: 16.0, weight: FontWeight.w500, color: c.mutedFg),
                  ),
                ),
              Container(
                padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: 1 * k),
                decoration: BoxDecoration(color: badgeBg, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
                child: Text(
                  badgeLabel,
                  style: TapText.sans(10.2143, height: 16.0, weight: FontWeight.w500, color: badgeFg),
                ),
              ),
            ],
          ),
          if (account.reloginNotice case final notice? when notice.isNotEmpty)
            Text(notice, style: TapText.sans(11.3, height: 17.0, color: c.warning)),
          if (timeText.isNotEmpty || account.isLoggedOut || account.isNeedsLogin)
            Text(
              [
                if (timeText.isNotEmpty) '最近观测：$timeText',
                if (account.isNeedsLogin) '尚未完成官方登录，请前往终端完成登录',
                if (account.isLoggedOut) (profileMode ? '尚未检测到有效登录，可重新登录此配置目录' : '已在外部退出登录，需重新登录后收录'),
              ].join(' · '),
              style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg),
            ),
          SizedBox(height: 2 * k),
          Wrap(
            spacing: 8 * k,
            runSpacing: 6 * k,
            children: [
              if (profileMode && account.canLaunchLogin && !state.locked)
                TapButton(
                  label: account.isNeedsLogin ? '前往登录' : '重新登录',
                  small: true,
                  primary: true,
                  onPressed: _busy ? null : () => unawaited(_loginExistingAccount(account)),
                ),
              if (account.isParked && !state.locked)
                TapButton(
                  label: switchingThis ? '正在切换…' : '切换到此账号',
                  small: true,
                  primary: true,
                  busy: switchingThis,
                  onPressed: _busy ? null : () => unawaited(_switchAccount(state, account)),
                ),
              TapButton(label: '改名', small: true, onPressed: _busy ? null : () => unawaited(_renameAccount(account))),
              if (canRemove)
                TapButton(
                  label: '删除',
                  small: true,
                  quietDanger: true,
                  onPressed: _busy ? null : () => unawaited(_deleteAccount(state, account)),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 新增帳號說明確認面板（showSheet：電腦置中對話框、手機自右側推入整頁）。
class _AddAccountConfirmSheet extends StatelessWidget {
  const _AddAccountConfirmSheet({required this.cliName, required this.command, required this.needCaptureFirst});

  final String cliName;
  final String command;
  final bool needCaptureFirst;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return DocScroll(
      top: 14,
      children: [
        Text(
          '将在终端中登录另一个账号。登录完成后，本机所有 $cliName 会话将改用新账号；原来的账号会先保存，之后可以切换回来。',
          style: TapText.sans(12.5, height: 19.0, weight: FontWeight.w500, color: c.fg),
        ),
        SizedBox(height: 10 * k),
        if (needCaptureFirst) ...[
          Container(
            padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
            decoration: BoxDecoration(
              color: c.brandSoft,
              border: Border.all(color: mix(c.brand, 0.35, c.border), width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            ),
            child: Text(
              '当前本机登录尚未收录。点击继续后，将先请您为当前登录命名并保存，随后打开终端运行登录命令。',
              style: TapText.sans(11.6, height: 17.5, color: c.fg),
            ),
          ),
          SizedBox(height: 10 * k),
        ],
        Container(
          padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
          decoration: BoxDecoration(
            color: c.panelBg,
            border: Border.all(color: c.border, width: k),
            borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
          ),
          child: Text('终端运行命令：$command', style: TapText.mono(11.4, height: 16.5, color: c.fg2)),
        ),
        SizedBox(height: 8 * k),
        Text('在终端中打开授权链接完成登录并粘贴回授权代码后，返回此页面即可命名并收录新账号。', style: TapText.sans(11.6, height: 17.5, color: c.mutedFg)),
        SizedBox(height: 18 * k),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          spacing: 8 * k,
          children: [
            TapButton(label: '取消', onPressed: () => Navigator.of(context).pop(false)),
            TapButton(
              label: needCaptureFirst ? '先收录并继续' : '打开终端登录',
              primary: true,
              onPressed: () => Navigator.of(context).pop(true),
            ),
          ],
        ),
      ],
    );
  }
}

/// 帳號命名／改名面板（showSheet：電腦置中對話框、手機自右側推入整頁）。
Future<String?> _showNameSheet(
  BuildContext context, {
  required String title,
  required String description,
  required String initial,
  required String confirmLabel,
}) => showSheet<String>(
  context,
  title: title,
  builder: (_) => _AccountNameSheet(description: description, initial: initial, confirmLabel: confirmLabel),
);

class _AccountNameSheet extends StatefulWidget {
  const _AccountNameSheet({required this.description, required this.initial, required this.confirmLabel});

  final String description;
  final String initial;
  final String confirmLabel;

  @override
  State<_AccountNameSheet> createState() => _AccountNameSheetState();
}

class _AccountNameSheetState extends State<_AccountNameSheet> {
  late final _controller = TextEditingController(text: widget.initial);
  final _focus = FocusNode();
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _submit() {
    final problem = validateAccountName(_controller.text);
    if (problem != null) {
      setState(() => _error = problem);
      return;
    }
    Navigator.of(context).pop(_controller.text.trim());
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final count = _controller.text.trim().runes.length;
    return DocScroll(
      top: 14,
      children: [
        Text(widget.description, style: TapText.sans(12.2, height: 18.5, color: c.fg2)),
        SizedBox(height: 14 * k),
        Row(
          children: [
            Expanded(
              child: Text(
                '账号名称',
                style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: c.fg2),
              ),
            ),
            Text('$count / $accountNameLimit', style: TapText.mono(10.8, height: 15.0, color: c.mutedFg)),
          ],
        ),
        SizedBox(height: 6 * k),
        Semantics(
          label: '账号名称',
          textField: true,
          child: FieldBox(
            controller: _controller,
            focus: _focus,
            placeholder: '例如：工作账号',
            autofocus: true,
            onChanged: (_) => setState(() => _error = null),
            onSubmitted: (_) => _submit(),
          ),
        ),
        if (_error case final err?) ...[SizedBox(height: 10 * k), FormError(err)],
        SizedBox(height: 18 * k),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          spacing: 8 * k,
          children: [
            TapButton(label: '取消', onPressed: () => Navigator.of(context).pop()),
            TapButton(label: widget.confirmLabel, primary: true, onPressed: _submit),
          ],
        ),
      ],
    );
  }
}

/// 切換帳號前的確認面板（照 CC Switch 簡化：有執行中會話亦可切換，並於本輪結束後自動重新連線）。
class _SwitchConfirmSheet extends StatefulWidget {
  const _SwitchConfirmSheet({
    required this.cliName,
    required this.targetName,
    required this.needCapture,
    this.isProfileMode = false,
    this.defaultCaptureName,
  });

  final String cliName;
  final String targetName;
  final bool needCapture;
  final bool isProfileMode;
  final String? defaultCaptureName;

  @override
  State<_SwitchConfirmSheet> createState() => _SwitchConfirmSheetState();
}

class _SwitchConfirmSheetState extends State<_SwitchConfirmSheet> {
  late final _capture = TextEditingController(text: widget.defaultCaptureName ?? '');
  final _focus = FocusNode();
  String? _error;

  @override
  void dispose() {
    _capture.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _confirm() {
    if (widget.needCapture) {
      final problem = validateAccountName(_capture.text);
      if (problem != null) {
        setState(() => _error = problem);
        return;
      }
      Navigator.of(context).pop((ok: true, captureName: _capture.text.trim()));
      return;
    }
    Navigator.of(context).pop((ok: true, captureName: null));
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return DocScroll(
      top: 14,
      children: [
        Text(
          widget.isProfileMode
              ? '切换后新启动与重新连接的 ${widget.cliName} 会话将改用该账号的独立配置目录；正在运行的会话会在本轮结束后尝试接续原对话，外部终端中的 ${widget.cliName} 不受影响。'
              : '切换后本机所有 ${widget.cliName} 会话将改用该账号；正在运行的会话会在本轮结束后重新连接，外部终端中的 ${widget.cliName} 需要重新启动。',
          style: TapText.sans(12.5, height: 19.0, weight: FontWeight.w500, color: c.fg),
        ),
        if (widget.needCapture) ...[
          SizedBox(height: 14 * k),
          Text('检测到当前本机登录尚未收录，请先为其命名以便切换时妥善保存：', style: TapText.sans(11.8, height: 17.8, color: c.fg2)),
          SizedBox(height: 6 * k),
          Semantics(
            label: '当前未收录账号名称',
            textField: true,
            child: FieldBox(
              controller: _capture,
              focus: _focus,
              placeholder: '输入当前账号名称',
              onChanged: (_) => setState(() => _error = null),
              onSubmitted: (_) => _confirm(),
            ),
          ),
        ],
        if (_error case final err?) ...[SizedBox(height: 10 * k), FormError(err)],
        SizedBox(height: 18 * k),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          spacing: 8 * k,
          children: [
            TapButton(label: '取消', onPressed: () => Navigator.of(context).pop()),
            TapButton(label: '确认切换', primary: true, onPressed: _confirm),
          ],
        ),
      ],
    );
  }
}

/// 通用確認面板（用於刪除、確認已登出、清除損壞檔；危險動作採 DangerButton 0.6s 防誤觸）。
class _ConfirmSheet extends StatelessWidget {
  const _ConfirmSheet({required this.description, required this.confirmLabel, this.danger = false, this.armKey});

  final String description;
  final String confirmLabel;
  final bool danger;
  final Object? armKey;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final btnHeight = (UiScale.touchOf(context) ? 42 : 34) * k;
    return DocScroll(
      top: 14,
      children: [
        Text(description, style: TapText.sans(12.2, height: 18.8, color: c.fg2)),
        SizedBox(height: 18 * k),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          spacing: 8 * k,
          children: [
            TapButton(label: '取消', onPressed: () => Navigator.of(context).pop(false)),
            if (danger)
              DangerButton(
                label: confirmLabel,
                armKey: armKey ?? confirmLabel,
                height: btnHeight,
                onPressed: () => Navigator.of(context).pop(true),
              )
            else
              TapButton(label: confirmLabel, primary: true, onPressed: () => Navigator.of(context).pop(true)),
          ],
        ),
      ],
    );
  }
}

/// 人工確認 `bind`／`replace` 的帳號挑選面板。
class _PickAccountSheet extends StatefulWidget {
  const _PickAccountSheet({required this.description, required this.accounts, required this.confirmLabel});

  final String description;
  final List<AgentAccount> accounts;
  final String confirmLabel;

  @override
  State<_PickAccountSheet> createState() => _PickAccountSheetState();
}

class _PickAccountSheetState extends State<_PickAccountSheet> {
  late String? _selectedId = widget.accounts.firstOrNull?.id;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final selected = widget.accounts.where((item) => item.id == _selectedId).firstOrNull;
    return DocScroll(
      top: 14,
      children: [
        Text(widget.description, style: TapText.sans(12.2, height: 18.5, color: c.fg2)),
        SizedBox(height: 12 * k),
        Container(
          decoration: BoxDecoration(
            color: c.bg,
            border: Border.all(color: c.border, width: k),
            borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (index, account) in widget.accounts.indexed) ...[
                if (index > 0) Container(height: k, color: c.border),
                FocusTap(
                  onTap: () => setState(() => _selectedId = account.id),
                  radius: TapSizes.radiusSm * k,
                  unit: k,
                  child: Semantics(
                    button: true,
                    selected: account.id == _selectedId,
                    label: '选择账号「${account.name}」',
                    excludeSemantics: true,
                    onTap: () => setState(() => _selectedId = account.id),
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => setState(() => _selectedId = account.id),
                      child: Container(
                        padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 10 * k),
                        color: account.id == _selectedId ? c.brandSoft : null,
                        child: Row(
                          spacing: 10 * k,
                          children: [
                            Container(
                              width: 16 * k,
                              height: 16 * k,
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: account.id == _selectedId ? c.brand : c.border,
                                  width: 1.5 * k,
                                ),
                              ),
                              child: account.id == _selectedId
                                  ? Container(
                                      width: 8 * k,
                                      height: 8 * k,
                                      decoration: BoxDecoration(color: c.brand, shape: BoxShape.circle),
                                    )
                                  : null,
                            ),
                            Expanded(
                              child: Text(
                                account.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TapText.sans(12.5, height: 18.0, weight: FontWeight.w500, color: c.fg),
                              ),
                            ),
                            Text(
                              accountStatusLabel(account),
                              style: TapText.sans(11.0, height: 16.0, color: c.mutedFg),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
        SizedBox(height: 18 * k),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          spacing: 8 * k,
          children: [
            TapButton(label: '取消', onPressed: () => Navigator.of(context).pop()),
            TapButton(
              label: widget.confirmLabel,
              primary: true,
              onPressed: selected == null ? null : () => Navigator.of(context).pop(selected),
            ),
          ],
        ),
      ],
    );
  }
}
