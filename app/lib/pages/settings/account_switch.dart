// 設定 → Agent → 多组配置：綁了帳號的配置按「使用此配置」時立即換本機登入。一個按鈕只送一次
// `POST /agents/{id}/account-switches`，由後端一次換登入、改新會話的預設、排定已連線的會話以原對話重新連接
// （與一鍵切換相同，不打斷這一輪）；這裡照 `GET …/{operationId}` 的進度分開寫「本机登录」與每個會話。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../api/models.dart' show Json, Session;
import '../../logic/agent_accounts.dart'
    show AgentAccountsApi, antigravityAccountRiskNotice, isLegacyRiskAckUnsupported, requiresAccountRiskNotice;
import '../../logic/agent_profiles.dart';
import '../../state/workspace.dart' show ServerSpace;
import '../../theme/theme.dart';
import '../../ui/agent_pages.dart' show DocScroll;
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/sheet.dart' show showSheet;
import 'agent_scope.dart';
import 'parts.dart' show IconSquare;

/// 帳號與換帳號的接口。
class AccountApi {
  const AccountApi(this.api, this.agent);

  final Api api;
  final String agent;

  String get _base => agentPath(agent);

  /// 已收錄的帳號（不含任何登入資料）。
  Future<List<AgentAccount>> list() async => agentAccounts(await api.get<Json>('$_base/accounts'));

  /// 換成 [profileId] 綁定的帳號或直接換成指定 [accountId]：只送這一筆，後端一次換登入、排定已連線會話重新連接。
  Future<AccountSwitch> start({
    String? profileId,
    String? accountId,
    String? captureName,
    required String requestId,
  }) async {
    final trimmedCapture = captureName?.trim();
    return AccountSwitch.fromJson(
      await api.post<Json>('$_base/account-switches', {
        'profileId': ?profileId,
        'accountId': ?accountId,
        if (trimmedCapture != null && trimmedCapture.isNotEmpty) 'captureName': trimmedCapture,
        'requestId': requestId,
      }),
      polled: false,
    );
  }

  Future<AccountSwitch> progress(String operationId) async => AccountSwitch.fromJson(
    await api.get<Json>('$_base/account-switches/${Uri.encodeComponent(operationId)}'),
    operationId: operationId,
    polled: true,
  );
}

/// 同一次點擊重送時後端照它認成同一個操作（冪等）。
String accountRequestId([math.Random? random]) {
  final source = random ?? math.Random.secure();
  return List.generate(16, (_) => source.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
}

/// 一次換帳號：送出、之後照操作 ID 查進度（還有會話在等時每 2 秒，之後每 6 秒看守有沒有變化），直到不必再查。
class AccountSwitchRun extends ChangeNotifier {
  AccountSwitchRun({
    required this.api,
    this.space,
    this.agentId,
    this.profileName = '',
    this.accountName,
    this.showDefaultProfile = true,
    this.onSwitched,
    this.onOperation,
    this.onMissing,
  });

  final AccountApi api;

  /// 所屬伺服器工作區與 CLI 識別碼（若後端支援 wsAccountSwitch，改以事件連線訂閱進度）。
  final ServerSpace? space;
  final String? agentId;

  /// 換成哪一組；查回時不知道（空的），照新會話預設的那一組寫。
  final String profileName;

  /// 綁定的帳號名稱（重新打開頁面查回時可能不知道，照 `activeAccountId` 對清單）。
  final String? accountName;

  /// 切換成功標題是否附帶「新会话默认使用…」；從帳號區塊直接切換帳號時設為 false。
  final bool showDefaultProfile;

  /// 本機登入換好的那一刻（重讀 /info：後端改了新會話預設的那一組）。
  final VoidCallback? onSwitched;

  /// 拿到操作 ID（記在這台裝置，重新打開頁面時查回）。
  final ValueChanged<String>? onOperation;

  /// 查回的操作已不在（過期、後端換過）：頁面收起說明塊、不再查回。
  final VoidCallback? onMissing;

  AccountSwitch? state;

  /// 送出中（其他卡片的操作停用）。
  var sending = false;

  /// 送不出去的原因（本機登入未變）。
  String? error;

  /// 查進度失敗的原因（照舊再查）。
  String? pollError;

  /// 查回的操作已不在（過期、後端換過）。
  var missing = false;

  Timer? _timer;
  String? _subscribedOp;
  var _disposed = false;
  var _announced = false;

  bool get _useWs => space?.wsAccountSwitch == true && (agentId ?? '').isNotEmpty;

  void _subscribe(String operationId) {
    final target = space;
    final agent = agentId;
    if (_disposed || target == null || agent == null || agent.isEmpty) return;
    if (_subscribedOp == operationId) return;
    if (_subscribedOp == null) {
      target.listen(_onEvent);
      target.onReady(_resubscribe);
    }
    _subscribedOp = operationId;
    target.send({'type': 'account-switch', 'on': true, 'agent': agent, 'operationId': operationId});
  }

  void _resubscribe() {
    final op = _subscribedOp;
    final agent = agentId;
    if (!_disposed && op != null && agent != null && agent.isNotEmpty) {
      space?.send({'type': 'account-switch', 'on': true, 'agent': agent, 'operationId': op});
    }
  }

  void _unsubscribe() {
    if (_subscribedOp == null) return;
    _subscribedOp = null;
    space?.unlisten(_onEvent);
    space?.offReady(_resubscribe);
    space?.send(const {'type': 'account-switch', 'on': false});
  }

  void _onEvent(Map<String, dynamic> message) {
    final current = state;
    if (_disposed ||
        current == null ||
        message['type'] != 'account-switch' ||
        message['agent'] != agentId ||
        message['operationId'] != current.operationId) {
      return;
    }
    if (message['missing'] == true) {
      missing = true;
      state = null;
      onMissing?.call();
      _settle();
      return;
    }
    if (message['progress'] is Map) {
      state = current.merge(AccountSwitch.fromJson((message['progress'] as Map).cast<String, dynamic>()));
      pollError = null;
      _settle();
    }
  }

  static const busyEvery = Duration(seconds: 2);
  static const watchEvery = Duration(seconds: 6);

  Future<void> start(String profileId) async {
    sending = true;
    error = null;
    _notify();
    try {
      final next = await api.start(profileId: profileId, requestId: accountRequestId());
      state = next;
      if (next.operationId.isNotEmpty) onOperation?.call(next.operationId);
    } on Object catch (failure) {
      error = '$failure';
    }
    sending = false;
    _settle();
  }

  /// 直接依帳號 ID 切換（帳號卡片「切换到此账号」，與配置切換共用同一套接口與進度展示）。
  Future<void> startForAccount(String accountId, {String? captureName}) async {
    sending = true;
    error = null;
    _notify();
    try {
      final next = await api.start(accountId: accountId, captureName: captureName, requestId: accountRequestId());
      state = next;
      if (next.operationId.isNotEmpty) onOperation?.call(next.operationId);
    } on Object catch (failure) {
      error = '$failure';
    }
    sending = false;
    _settle();
  }

  /// 重新打開頁面：照記著的操作 ID 查回。
  Future<void> resume(String operationId) async {
    // 頁面在 initState 裡呼叫：這裡不通知（還沒畫第一次），查到了再通知。
    state = AccountSwitch(operationId: operationId);
    if (_useWs) {
      _subscribe(operationId);
      return;
    }
    await _poll();
  }

  Future<void> _poll() async {
    final current = state;
    if (_disposed || current == null || current.operationId.isEmpty) return;
    try {
      state = current.merge(await api.progress(current.operationId));
      pollError = null;
    } on ApiError catch (failure) {
      if (failure.status == 404) {
        missing = true;
        state = null;
        onMissing?.call();
        if (_disposed) return;
      } else {
        pollError = failure.message;
      }
    } on Object catch (failure) {
      pollError = '$failure';
    }
    _settle();
  }

  void _settle() {
    if (_disposed) return;
    final current = state;
    if (current != null && current.switched && !_announced) {
      _announced = true;
      onSwitched?.call();
    }
    _timer?.cancel();
    if (current != null && current.operationId.isNotEmpty && !current.done && !missing) {
      if (_useWs) {
        _subscribe(current.operationId);
      } else {
        _timer = Timer(current.busy ? busyEvery : watchEvery, () => unawaited(_poll()));
      }
    } else {
      _unsubscribe();
    }
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _unsubscribe();
    _timer?.cancel();
    super.dispose();
  }
}

/// 卡片上面的說明塊：上面寫本機登入（正在切换、已切换、未切换、曾切換成功但待確認），接著外部 CLI 的提示，下面是已連線的
/// 會話一個一列（已排定、正在重新连接、已重新连接、失败与原因、下次启动时生效）。
class AccountSwitchPanel extends StatelessWidget {
  const AccountSwitchPanel({
    super.key,
    required this.run,
    required this.scope,
    required this.accounts,
    required this.onClose,
  });

  final AccountSwitchRun run;
  final AgentScope scope;

  /// 已收錄的帳號（照 `activeAccountId` 寫名稱）。
  final List<AgentAccount> accounts;

  /// 收起；送出中是 null（停用）。
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final text = TapText.sans(12.0714, height: 18.1071, color: c.fg2);
    final muted = text.copyWith(color: c.mutedFg);
    final strong = text.copyWith(color: c.fg, fontWeight: tapWeight(FontWeight.w600));
    Widget line(Widget icon, String words, TextStyle style, {Widget? trailing}) => Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 8 * k,
      children: [
        SizedBox(
          width: 14 * k,
          child: Padding(
            padding: EdgeInsets.only(top: 2 * k),
            child: icon,
          ),
        ),
        Expanded(child: Text(words, style: style)),
        ?trailing,
      ],
    );
    TapIconView icon(TapIcon glyph, Color color) => TapIconView(glyph, size: 14 * k, color: color);

    Widget body() {
      final state = run.state;
      final account = run.accountName ?? accounts.where((item) => item.id == state?.activeAccountId).firstOrNull?.name;
      final who = account != null ? '「$account」' : '绑定的账号';
      final profile = run.profileName.isNotEmpty
          ? run.profileName
          : (run.showDefaultProfile ? pickProfile(scope.agent.json)?.name ?? '' : '');
      final close = IconSquare(icon: TapIcon.x, label: '收起', size: 24 * k, glyph: 13, onTap: onClose);
      final agentName = scope.name;
      // 本機登入那一行：沒換成、換好後又被改過（不能沿用成功）、換好了、還在換。
      final Widget head;
      if (run.error case final error?) {
        head = line(icon(TapIcon.circleX, c.destructive), '本机登录未切换：$error', strong, trailing: close);
      } else if (run.missing) {
        head = line(icon(TapIcon.info, c.mutedFg), '这次切换的进度已不可查询。', strong, trailing: close);
      } else if (state != null && state.failed) {
        head = line(
          icon(TapIcon.circleX, c.destructive),
          '本机登录未切换${state.error != null ? '：${state.error}' : '。'}',
          strong,
          trailing: close,
        );
      } else if (state != null && state.drifted) {
        head = line(
          icon(TapIcon.triangleAlert, c.warning),
          '曾切换成功，目前待确认：本机登录已变化，尚未确认当前账号。',
          strong.copyWith(color: c.warning),
          trailing: close,
        );
      } else if (state != null && state.switched) {
        final defaultHint = profile.isEmpty || state.error != null ? '' : '新会话默认使用「$profile」。';
        head = line(icon(TapIcon.circleCheck, c.brand), '本机登录已切换到$who。$defaultHint', strong, trailing: close);
      } else {
        head = line(
          Spinner(size: 12 * k, color: c.brand),
          '正在切换本机登录到$who…',
          strong,
          trailing: close,
        );
      }
      final waitingRows = state != null && (state.switched || state.drifted) && !state.failed;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          head,
          // 已換號但配置未設為預設或個別排程有錯：另外列出錯誤，不誤寫為「本机登录未切换」。
          if (state != null && state.switched && state.error != null)
            line(icon(TapIcon.circleX, c.destructive), state.error!, text.copyWith(color: c.destructive)),
          if (state != null && state.drifted)
            Padding(
              padding: EdgeInsets.only(left: 22 * k),
              child: Text(
                state.watchStatus == AccountWatchStatus.needsManual
                    ? '已暂停以该账号启动或重新连接会话。请关闭外部仍在运行的 $agentName，然后再次点击「使用此配置」。'
                    : '正在核对当前登录，核对完成前不以该账号启动或重新连接会话。',
                style: muted,
              ),
            ),
          if (state?.externalAction != null && !(state?.failed ?? false))
            line(
              icon(TapIcon.triangleAlert, c.warning),
              '请重新启动外部 ${scope.id}：终端或编辑器中已打开的 ${scope.id} 仍在使用原账号。',
              text.copyWith(color: c.warning),
            ),
          if (waitingRows) ...[
            Padding(
              padding: EdgeInsets.only(left: 22 * k),
              child: Text(
                accountSessionsSummary(state, agentName),
                style: state.sessions.any((item) => item.status == AccountSessionStatus.failed)
                    ? text.copyWith(color: c.destructive)
                    : muted,
              ),
            ),
            // 換好後登入又被改過時不寫：核對完成前不以該帳號重新連接。
            if (!state.drifted && state.sessions.any((item) => item.status != AccountSessionStatus.reconnected))
              Padding(
                padding: EdgeInsets.only(left: 22 * k),
                child: Text('已连接的会话在这一轮结束、后台命令结束且输入框没有尚未发送的文字后，以原对话重新连接，不打断当前工作。', style: muted),
              ),
            for (final session in state.sessions)
              Padding(
                padding: EdgeInsets.only(left: 22 * k),
                child: _AccountSessionRow(session: session, scope: scope),
              ),
          ],
          if (run.pollError case final error?)
            Padding(
              padding: EdgeInsets.only(left: 22 * k),
              child: Text('无法读取进度：$error。稍后自动重试。', style: muted),
            ),
        ],
      );
    }

    final space = scope.space;
    return Semantics(
      container: true,
      liveRegion: true,
      child: Container(
        padding: EdgeInsets.fromLTRB(14 * k, 10 * k, 10 * k, 10 * k),
        decoration: BoxDecoration(
          color: c.brandSoft,
          border: Border.all(color: mix(c.brand, 0.35, c.border), width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
        ),
        // 進度與會話清單（名稱）變了就重畫。
        child: ListenableBuilder(
          listenable: space == null ? run : Listenable.merge([run, space]),
          builder: (_, _) => body(),
        ),
      ),
    );
  }
}

/// 一個會話一列：名稱（團隊成員多一個小標）與狀態。
class _AccountSessionRow extends StatelessWidget {
  const _AccountSessionRow({required this.session, required this.scope});

  final AccountSwitchSession session;
  final AgentScope scope;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final sessions = scope.sessions;
    Session? find(String? id) => id == null ? null : sessions.where((item) => item.id == id).firstOrNull;
    final known = find(session.newId) ?? find(session.oldId);
    final name = known == null
        ? '会话 ${session.oldId.substring(0, math.min(8, session.oldId.length))}'
        : (known.name ?? '').isNotEmpty
        ? known.name!
        : known.title;
    final member = scope.teams.any(
      (team) => team.members.any((item) => item.sessionId == session.oldId || item.sessionId == session.newId),
    );
    final status = accountSessionLabel(session);
    final color = status.failed
        ? c.destructive
        : status.done
        ? c.success
        : session.status == AccountSessionStatus.nextLaunch
        ? c.mutedFg
        : c.fg2;
    return Semantics(
      container: true,
      label: '$name：${status.label}',
      excludeSemantics: true,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8 * k,
        children: [
          Expanded(
            child: Text.rich(
              TextSpan(
                children: [
                  TextSpan(text: name),
                  if (member)
                    TextSpan(
                      text: '  团队成员',
                      style: TapText.sans(10.5, height: 18.1071, color: c.mutedFg),
                    ),
                ],
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TapText.sans(12.0714, height: 18.1071, color: c.fg),
            ),
          ),
          Flexible(
            child: Text(
              status.label,
              textAlign: TextAlign.right,
              style: TapText.sans(12.0714, height: 18.1071, color: color),
            ),
          ),
        ],
      ),
    );
  }
}

/// 讀那台的帳號清單（舊後端或讀不到時是空的），並同步更新 [AgentScope.accounts] 內的風險確認狀態。
Future<List<AgentAccount>> loadAccounts(AgentScope scope) async {
  try {
    final state = await AgentAccountsApi(scope.api, scope.id).list();
    scope.setAccounts(state);
    return [
      for (final item in state.accounts)
        AgentAccount(id: item.id, name: item.name, status: item.status, active: item.active),
    ];
  } on Object catch (_) {
    return const [];
  }
}

/// Antigravity 帳號收錄與切換的醒目風險說明橫幅（僅在 Antigravity 顯示，Claude Code、Codex 不顯示）。
class AccountRiskNoticeBanner extends StatelessWidget {
  const AccountRiskNoticeBanner({super.key, required this.cliId});

  final String cliId;

  @override
  Widget build(BuildContext context) {
    if (!requiresAccountRiskNotice(cliId)) return const SizedBox.shrink();
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Semantics(
      container: true,
      child: Container(
        key: ValueKey('account-risk-notice:$cliId'),
        padding: EdgeInsets.all(14 * k),
        decoration: BoxDecoration(
          color: c.warning.withValues(alpha: 0.08),
          border: Border.all(color: c.warning.withValues(alpha: 0.45), width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 6 * k,
          children: [
            Row(
              spacing: 6 * k,
              children: [
                TapIconView(TapIcon.triangleAlert, size: 15 * k, color: c.warning),
                Expanded(
                  child: Text(
                    'Antigravity 账号功能风险提示',
                    style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w600, color: c.warning),
                  ),
                ),
              ],
            ),
            Text(antigravityAccountRiskNotice, style: TapText.sans(11.6071, height: 17.8, color: c.fg)),
          ],
        ),
      ),
    );
  }
}

/// 第一次收錄或切換 Antigravity 帳號前的風險確認；確認後寫入伺服器設定，同一伺服器換裝置不需再確認。
/// 非 Antigravity（例如 Claude Code、Codex）一律直接回傳 true，不詢問。
Future<bool> ensureAccountRiskAcknowledged(BuildContext context, AgentScope scope) async {
  if (!scope.requiresAccountRiskAck) return true;
  if (scope.accounts == null) {
    try {
      final state = await AgentAccountsApi(scope.api, scope.id).list();
      scope.setAccounts(state);
    } on Object catch (_) {}
  }
  if (!context.mounted) return false;
  if (scope.isAccountRiskAcknowledged) return true;
  final confirmed = await showSheet<bool>(
    context,
    title: 'Antigravity 账号功能风险提示',
    builder: (_) => _AccountRiskConfirmSheet(scope: scope),
  );
  return confirmed == true;
}

class _AccountRiskConfirmSheet extends StatefulWidget {
  const _AccountRiskConfirmSheet({required this.scope});

  final AgentScope scope;

  @override
  State<_AccountRiskConfirmSheet> createState() => _AccountRiskConfirmSheetState();
}

class _AccountRiskConfirmSheetState extends State<_AccountRiskConfirmSheet> {
  var _saving = false;
  String? _error;

  Future<void> _confirm() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    final scope = widget.scope;
    try {
      await AgentAccountsApi(scope.api, scope.id).acknowledgeRisk();
      scope.markAccountRiskAcknowledged();
      if (mounted) Navigator.of(context).pop(true);
    } on Object catch (error) {
      // 僅在確認連到尚未提供 `/risk-ack` 端點的舊後端時降級本機記憶；新後端或帶結構化錯誤的 404 一律顯示錯誤不放行。
      if (isLegacyRiskAckUnsupported(error, scope.accounts)) {
        scope.markAccountRiskAcknowledged(localFallback: true);
        if (mounted) Navigator.of(context).pop(true);
        return;
      }
      if (mounted) {
        setState(() {
          _saving = false;
          final msg = error is ApiError ? error.message.trim() : '$error';
          _error = msg.isNotEmpty ? msg : '保存风险确认状态失败';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return DocScroll(
      top: 14,
      children: [
        Container(
          padding: EdgeInsets.all(12 * k),
          decoration: BoxDecoration(
            color: c.warning.withValues(alpha: 0.08),
            border: Border.all(color: c.warning.withValues(alpha: 0.45), width: k),
            borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 8 * k,
            children: [
              Padding(
                padding: EdgeInsets.only(top: 2 * k),
                child: TapIconView(TapIcon.triangleAlert, size: 15 * k, color: c.warning),
              ),
              Expanded(
                child: Text(antigravityAccountRiskNotice, style: TapText.sans(12.2, height: 18.8, color: c.fg)),
              ),
            ],
          ),
        ),
        SizedBox(height: 10 * k),
        Text(
          (widget.scope.accounts != null && !widget.scope.accounts!.hasServerRiskAck)
              ? '当前执行内核版本较旧，确认后仅保存在当前设备，后续在此设备上收录或切换账号不再重复提示。'
              : '确认后将保存至当前服务器设置，后续收录或切换账号、以及在其他设备上连接此服务器时，不再重复提示。',
          style: TapText.sans(11.6, height: 17.5, color: c.mutedFg),
        ),
        if (_error case final err? when err.isNotEmpty) ...[SizedBox(height: 10 * k), FormError(err)],
        SizedBox(height: 18 * k),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          spacing: 8 * k,
          children: [
            TapButton(label: '取消', onPressed: _saving ? null : () => Navigator.of(context).pop(false)),
            TapButton(
              label: _saving ? '正在保存…' : '我已知晓风险，继续',
              primary: true,
              busy: _saving,
              onPressed: _saving ? null : () => unawaited(_confirm()),
            ),
          ],
        ),
      ],
    );
  }
}
