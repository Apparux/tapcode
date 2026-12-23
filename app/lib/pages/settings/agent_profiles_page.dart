// 設定 → Agent → 某個 CLI 的「多组配置」那一頁（web/src/AgentDetail.tsx 的 ProfilesPage、ProfileCard）：一組一張卡（名稱、
// 「默认」標記、這一組改了的幾項、被 CLI 自己的設定蓋過的變數提醒、測試與結果、編輯），最後一張是「新增配置」，底下
// 一段說明。點「编辑」「新增配置」推入編輯的那一頁（profile_sheet.dart）；那一頁按「使用此配置」時回到這裡，由這一頁照
// 卡片上的同一條路切換。樣式照 web/src/agents.css 的「配置」，數字照 app/tool/spec/agent-sub1.mjs 量的。
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show PathMetric;

import 'package:flutter/widgets.dart';

import '../../api/models.dart' show Session;
import '../../logic/agent_kinds.dart' show hasTranscript;
import '../../logic/agent_launch.dart';
import '../../logic/agent_profiles.dart';
import '../../theme/theme.dart';
import '../../ui/agent_pages.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx, hitOf;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import 'account_switch.dart';
import 'agent_scope.dart';
import 'parts.dart' show IconSquare;
import 'profile_sheet.dart';

/// 最多幾組（到了就不再放「新增配置」）。
const _profileLimit = 12;

class ProfilesPage extends StatefulWidget {
  const ProfilesPage({super.key, required this.scope});

  final AgentScope scope;

  @override
  State<ProfilesPage> createState() => _ProfilesPageState();
}

/// 切換過後的提議：換到哪一組，可以一起切換的正在運行的會話（其中幾個是團隊成員），按了之後每個會話的結果。
class _SwitchOffer {
  _SwitchOffer({required this.profile, required this.name, required this.sessions, required this.members});

  final String profile;
  final String name;
  final List<Session> sessions;

  /// 團隊成員的會話（照團隊清單）。
  final Set<String> members;

  /// 後端回的每個會話的結果（一次送出，見 [ProfileApplyResult]）；還沒送是 null。
  Map<String, ProfileApplyResult>? results;

  /// 送出中（卡片、按鈕都停用）；送不出去的原因。
  var applying = false;
  String? error;
}

class _ProfilesPageState extends State<ProfilesPage> {
  /// 正在換成哪一組（送出中不再接受別的點擊）。
  String? _switching;

  /// 換不成的那一組與原因（照舊停在原本的那一組）。
  ({String id, String message})? _failure;
  _SwitchOffer? _offer;

  /// 綁了帳號的配置按「使用此配置」時的那一次換帳號；重新打開頁面時照記著的操作 ID 查回。
  AccountSwitchRun? _account;

  /// 正在換成哪一組綁的帳號（送出中那張卡寫「正在切换…」）。
  String? _accountProfile;

  /// 已收錄的帳號（後端能立即換帳號時才讀；卡片寫綁定的帳號名稱）。
  var _accounts = const <AgentAccount>[];

  /// 帳號清單讀到了（讀到之前不判斷「本机当前登录的不是绑定的账号」）。
  var _accountsLoaded = false;

  AgentScope get scope => widget.scope;

  @override
  void initState() {
    super.initState();
    // 電腦上推入編輯頁時這一頁收起，回來時重建：在第一格之後接編輯頁交過來的「使用此配置」；手機上這一頁一直在，照通知接。
    scope.addListener(_takeUse);
    WidgetsBinding.instance.addPostFrameCallback((_) => _takeUse());
    if (scope.switchesAccounts) {
      unawaited(_loadAccounts());
      if (scope.accountSwitch case final operation?) {
        final run = _newRun(name: '');
        _account = run;
        unawaited(run.resume(operation));
      }
    }
  }

  /// 換帳號的進度變了：卡片跟著重畫（送出中停用、登入待確認時正在用的那一組也能再按）。
  void _accountChanged() {
    if (mounted) setState(() {});
  }

  void _dropAccount() {
    final run = _account;
    if (run != null) {
      run.removeListener(_accountChanged);
      run.dispose();
    }
    _account = null;
  }

  @override
  void dispose() {
    scope.removeListener(_takeUse);
    _dropAccount();
    super.dispose();
  }

  /// 編輯頁按了「使用此配置」：照卡片上的同一條路切換（送出中時不接）。
  void _takeUse() {
    if (!mounted) return;
    final id = scope.takePendingUse();
    if (id == null) return;
    final profile = agentProfiles(scope.agent.json).where((item) => item.id == id).firstOrNull;
    if (profile != null) unawaited(_use(profile));
  }

  Future<void> _loadAccounts() async {
    final list = await loadAccounts(scope);
    if (mounted) {
      setState(() {
        _accounts = list;
        _accountsLoaded = true;
      });
    }
  }

  /// 查回時不知道配置名稱（[name] 是空的）：說明塊照新會話預設的那一組寫（重讀 /info 之後就是換成的那一組）。
  AccountSwitchRun _newRun({required String name, String? account}) => AccountSwitchRun(
    api: AccountApi(scope.api, scope.id),
    space: scope.space,
    agentId: scope.id,
    profileName: name,
    accountName: account,
    onOperation: (operation) => scope.accountSwitch = operation,
    // 操作已不在：不再查回，說明塊收起。
    onMissing: () {
      if (mounted) _closeAccount();
    },
    // 換好了：後端改了新會話預設的那一組，重讀 /info；帳號清單的「当前登录」也重讀。
    onSwitched: () {
      unawaited(scope.reloadInfo());
      unawaited(_loadAccounts());
    },
  )..addListener(_accountChanged);

  /// 綁了帳號的配置：只送一筆換帳號，不先改預設再一鍵切換；後端一次換登入、改預設、排定已連線的會話重新連接。
  Future<void> _switchAccount(ProfileSummary profile) async {
    if (_busy) return;
    if (!await ensureAccountRiskAcknowledged(context, scope) || !mounted) return;
    _dropAccount();
    final run = _newRun(
      name: profile.name,
      account: _accounts.where((item) => item.id == profile.accountId).firstOrNull?.name,
    );
    setState(() {
      _account = run;
      _accountProfile = profile.id;
      _offer = null;
      _failure = null;
    });
    scope.accountSwitch = null;
    await run.start(profile.id);
    if (mounted) setState(() {});
  }

  /// 收起換帳號的說明塊：不再查進度，也不在重新打開頁面時查回。
  void _closeAccount() {
    scope.accountSwitch = null;
    setState(_dropAccount);
  }

  /// 正在切換、一鍵切換或換帳號送出中：卡片的操作都停用，免得兩件事交錯。
  bool get _busy => _switching != null || (_offer?.applying ?? false) || (_account?.sending ?? false);

  /// 卡片、鍵盤或「使用此配置」：新會話預設用這一組。成功了照後端回的 CLI 換上清單（新會話頁一起換），再看有沒有正在運行
  /// 的會話可以一起切換；失敗了照舊停在原本的那一組，寫上原因。
  Future<void> _use(ProfileSummary profile) async {
    if (_busy) return;
    // 綁了帳號、後端能立即換帳號：換號會連同預設一起改，正在用的那一組也可以再按一次（換成它綁的帳號）。
    if (scope.switchesAccounts && profile.accountId != null) return _switchAccount(profile);
    if (profile.id == scope.agent.defaultProfile) return;
    setState(() {
      _switching = profile.id;
      _failure = null;
    });
    try {
      final next = await ProfileApi(scope.api, scope.id).setDefault(profile.id);
      scope.putAgent(next);
      final members = {
        for (final team in scope.teams)
          for (final member in team.members) member.sessionId,
      };
      final sessions = profileSwitchTargets(scope.sessions, scope.id, profile.id);
      if (mounted) {
        if (_account != null) scope.accountSwitch = null;
        // 換成沒綁帳號的一組：上一次換帳號的說明塊收起（不再查進度）。
        setState(() {
          _dropAccount();
          _offer = _SwitchOffer(
            profile: profile.id,
            name: profile.name,
            sessions: sessions,
            members: {
              for (final session in sessions)
                if (members.contains(session.id)) session.id,
            },
          );
        });
      }
    } on Object catch (error) {
      if (mounted) setState(() => _failure = (id: profile.id, message: '$error'));
    }
    if (mounted) setState(() => _switching = null);
  }

  /// 把正在運行的會話一起切換到這一組：送一次給後端，全部記下這一組、排定，由後端每秒的迴圈做（空著而且安靜的
  /// 一兩秒內就做，工作中的做完這一輪，有背景命令或沒送出的字的等你在會話裡決定），不在這裡一個一個等；離開這一頁也照做。
  Future<void> _applyAll(_SwitchOffer offer) async {
    if (offer.applying || offer.results != null) return;
    setState(() {
      offer.applying = true;
      offer.error = null;
    });
    try {
      final body = await ProfileApi(scope.api, scope.id).apply(offer.profile);
      offer.results = profileApplyResults(body);
    } on Object catch (error) {
      offer.error = '$error';
    }
    offer.applying = false;
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: scope,
    builder: (context, _) {
      final k = cssPx(context);
      final agent = scope.agent;
      final profiles = agentProfiles(agent.json);
      final testable = scope.can('agentChecks') && agent.available;
      final busy = _busy;
      final accounts = scope.switchesAccounts;
      // 帳號清單讀到之前不寫（不先寫成「未收录的账号」）。
      String? accountOf(ProfileSummary profile) => !accounts || profile.accountId == null || !_accountsLoaded
          ? null
          : _accounts.where((item) => item.id == profile.accountId).firstOrNull?.name ?? '未收录的账号';
      void edit(String? id) => unawaited(openProfilePage(context, scope: scope, id: id));
      Widget card(ProfileSummary profile, {required bool fill}) => ProfileCard(
        key: ValueKey('profile:${profile.id}'),
        scope: scope,
        profile: profile,
        isDefault: profile.id == agent.defaultProfile,
        account: accountOf(profile),
        // 正在用的那一組綁了帳號、本機登入的卻不是它（例如剛綁上）：也可以按「使用此配置」換成它。
        // 換好後登入又被改過（待確認）時也可以：說明塊請你處理後再按一次。
        loginNote: !accounts || profile.accountId == null
            ? null
            : (_account?.state?.drifted ?? false)
            ? '本机登录尚未确认。'
            : _accountsLoaded && !_accounts.any((item) => item.id == profile.accountId && item.active)
            ? '本机当前登录的不是绑定的账号。'
            : null,
        testable: testable,
        shadowed: shadowedBy(scope.current, agent.id, profile.env),
        fill: fill,
        // 送出中「编辑」也停用：面板裡的「使用此配置」不能繞過停用。
        onEdit: busy ? null : () => edit(profile.id),
        // 切換中、一鍵切換送出中都停用，免得兩件事交錯。
        onUse: busy ? null : () => unawaited(_use(profile)),
        switching: _switching == profile.id || ((_account?.sending ?? false) && _accountProfile == profile.id),
        failure: _failure?.id == profile.id ? _failure!.message : null,
      );
      final offer = _offer;
      final account = _account;
      return Padding(
        // `.agent-page > .settings-section { margin-top: 22px }`。
        padding: EdgeInsets.only(top: 22 * k),
        child: SettingsSection(
          card: false,
          note: DocNote(
            '要在几套设置之间切换（例如官方订阅与中转站）时使用：点击卡片或「使用此配置」，新会话默认使用这一组，正在运行的会话可以一并切换；开会话时也可以另选一组。每一组只在 ${scope.name} 自己的设置之上改几项，未填写的沿用它的设置。只用一套设置时无需配置。',
          ),
          children: [
            if (accounts && scope.requiresAccountRiskAck)
              Padding(
                padding: EdgeInsets.only(bottom: 10 * k),
                child: AccountRiskNoticeBanner(cliId: scope.id),
              ),
            if (agent.launchError case final error? when error.isNotEmpty)
              Padding(
                padding: EdgeInsets.only(bottom: 10 * k),
                child: FormError(error),
              ),
            if (account != null)
              Padding(
                padding: EdgeInsets.only(bottom: 10 * k),
                child: ListenableBuilder(
                  listenable: account,
                  builder: (_, _) => AccountSwitchPanel(
                    run: account,
                    scope: scope,
                    accounts: _accounts,
                    // 送出中不能收起：收起會清掉送出中的狀態，卡片又點得動。
                    onClose: account.sending ? null : _closeAccount,
                  ),
                ),
              ),
            if (offer != null && offer.profile == agent.defaultProfile)
              Padding(
                padding: EdgeInsets.only(bottom: 10 * k),
                child: _SwitchPanel(
                  offer: offer,
                  scope: scope,
                  onApply: () => unawaited(_applyAll(offer)),
                  // 一鍵切換送出中不能收起：收起會清掉送出中的狀態，卡片又點得動。
                  onClose: offer.applying ? null : () => setState(() => _offer = null),
                ),
              ),
            // 兩欄（每欄至少 260），窄的時候一欄；同一列的卡片一樣高。
            LayoutBuilder(
              builder: (context, constraints) {
                final gap = 10 * k;
                final columns = math.max(1, ((constraints.maxWidth + gap) / (260 * k + gap)).floor());
                final cells = <Widget>[
                  for (final profile in profiles) card(profile, fill: columns > 1),
                  if (profiles.length < _profileLimit) _NewCard(onTap: () => edit(null)),
                ];
                if (columns == 1) {
                  return Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: gap, children: cells);
                }
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: gap,
                  children: [
                    for (var start = 0; start < cells.length; start += columns)
                      IntrinsicHeight(
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          spacing: gap,
                          children: [
                            for (var index = start; index < start + columns; index++)
                              Expanded(child: index < cells.length ? cells[index] : const SizedBox.shrink()),
                          ],
                        ),
                      ),
                  ],
                );
              },
            ),
          ],
        ),
      );
    },
  );
}

/// 切換成功後的那一塊（卡片上面）：已切換到哪一組；有正在運行的會話時，一顆按鈕把它們一起切換過去（團隊成員也算，數量
/// 另外寫），按了之後一個會話一列寫現在走到哪裡（照會話清單即時更新：排定、等你決定、重新連接中、已切換）。
class _SwitchPanel extends StatelessWidget {
  const _SwitchPanel({required this.offer, required this.scope, required this.onApply, required this.onClose});

  final _SwitchOffer offer;
  final AgentScope scope;
  final VoidCallback onApply;

  /// 收起；送出中是 null（停用）。
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final text = TapText.sans(12.0714, height: 18.1071, color: c.fg2);
    final muted = text.copyWith(color: c.mutedFg);
    final count = offer.sessions.length;
    final members = offer.members.length;
    final results = offer.results;
    final agentName = scope.name;
    // 每次重畫都重新建（會話清單變了，每一列跟著換）。
    Widget body() => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 6 * k,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 8 * k,
          children: [
            Padding(
              padding: EdgeInsets.only(top: 2 * k),
              child: TapIconView(TapIcon.circleCheck, size: 14 * k, color: c.brand),
            ),
            Expanded(
              child: Text(
                '已切换到「${offer.name}」。新会话默认使用此配置。',
                style: text.copyWith(color: c.fg, fontWeight: tapWeight(FontWeight.w600)),
              ),
            ),
            IconSquare(icon: TapIcon.x, label: '收起', size: 24 * k, glyph: 13, onTap: onClose),
          ],
        ),
        if (count == 0)
          Text('$agentName 没有其他正在运行的会话。', style: muted)
        else ...[
          Text(
            [
              '正在运行的 $count 个 $agentName 会话仍在使用其他配置',
              if (members > 0) '（其中 $members 个是团队成员的会话）',
              '。切换后，空闲的会话随即重新连接，工作中的会话在这一轮结束后重新连接；后台仍有命令在运行或输入框里有尚未发送文字的会话，等你在会话里决定。',
            ].join(),
            style: muted,
          ),
          if (!scope.can('profileApply'))
            Text('当前执行内核不支持一并切换，请在各会话中切换配置。', style: muted)
          else if (results == null) ...[
            Align(
              alignment: Alignment.centerLeft,
              // 按鈕自成一個語意節點：不然跟整塊說明併成一顆按鈕，讀屏整段唸完、點的也是整塊。
              child: Semantics(
                container: true,
                child: TapButton(
                  label: offer.applying ? '正在切换…' : '将正在运行的 $count 个会话切换到此配置',
                  small: true,
                  primary: true,
                  onPressed: offer.applying ? null : onApply,
                ),
              ),
            ),
            if (offer.error case final error?) FormError('切换失败：$error'),
          ] else
            for (final session in offer.sessions)
              _SwitchRow(
                session: session,
                result: results[session.id],
                member: offer.members.contains(session.id),
                scope: scope,
              ),
        ],
      ],
    );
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
        // 會話清單變了（排定、重新連接好了）就重畫每一列。
        child: space == null ? body() : ListenableBuilder(listenable: space, builder: (_, _) => body()),
      ),
    );
  }
}

/// 一個會話一列：名稱（團隊成員多一個小標）與現在走到哪裡。排定之後照會話清單寫（同設定頁「仍在使用旧配置」那份清單的
/// 寫法）：這一輪完成後重新连接、即将重新连接、後台仍有命令或輸入框有字時請在會話裡決定、正在重新连接；換好了（被新的
/// 會話取代）寫「已切换」。
class _SwitchRow extends StatelessWidget {
  const _SwitchRow({required this.session, required this.result, required this.member, required this.scope});

  final Session session;
  final ProfileApplyResult? result;
  final bool member;
  final AgentScope scope;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final name = (session.name ?? '').isNotEmpty ? session.name! : session.title;
    final sessions = scope.sessions;
    final now = sessions.where((item) => item.id == session.id).firstOrNull;
    final replaced = sessions.any((item) => item.replaces == session.id) || (now?.reconnect?.done ?? false);
    final phase = now == null ? null : reconnectPhase(now);
    final (label, color) = switch (result) {
      ProfileApplyResult.same => ('配置相同，无需重新连接', c.mutedFg),
      ProfileApplyResult.skipped => ('无法接回原对话，已跳过', c.mutedFg),
      _ when replaced => ('已切换', c.success),
      _ when phase == ReconnectPhase.failed => (reconnectStatus(now!), c.destructive),
      _ when phase == ReconnectPhase.held => (reconnectStatus(now!), c.warning),
      _ when phase != null => (reconnectStatus(now!), c.fg2),
      _ when now == null || now.status != 'running' => ('会话已结束', c.mutedFg),
      _ => ('已排定', c.fg2),
    };
    return Semantics(
      container: true,
      label: '$name：$label',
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
              label,
              textAlign: TextAlign.right,
              style: TapText.sans(12.0714, height: 18.1071, color: color),
            ),
          ),
        ],
      ),
    );
  }
}

/// 一組配置的卡片（`.profile-card`）：1 的框（預設的那一組是品牌色的框）、圓角 12、留白 12／14／8。
class ProfileCard extends StatefulWidget {
  const ProfileCard({
    super.key,
    required this.scope,
    required this.profile,
    required this.isDefault,
    required this.testable,
    required this.shadowed,
    required this.onEdit,
    this.fill = false,
    this.onUse,
    this.switching = false,
    this.failure,
    this.account,
    this.loginNote,
  });

  final AgentScope scope;
  final ProfileSummary profile;
  final bool isDefault;
  final bool testable;

  /// 這一組裡會被 CLI 自己的設定蓋過、不生效的變數。
  final List<String> shadowed;

  /// 打開編輯面板；送出中是 null（停用）。
  final VoidCallback? onEdit;

  /// 跟同一列的卡片一樣高（底下那一列按鈕貼著底）。
  final bool fill;

  /// 「使用此配置」（點卡片主區、鍵盤選取或按鈕）：新會話預設用這一組；正在切換別的那一組時是 null。
  final VoidCallback? onUse;

  /// 正在換成這一組（送出中）。
  final bool switching;

  /// 換不成的原因（照舊停在原本的那一組）。
  final String? failure;

  /// 綁定的帳號名稱（後端能立即換帳號、這一組綁了帳號時才有）：卡片多寫一列「账号」，「使用此配置」會立即換本機
  /// 登入。
  final String? account;

  /// 綁了帳號、本機登入的不是它或尚未確認時的說明：正在用的這一組也放「使用此配置」（再換一次）。
  final String? loginNote;

  bool get useAgain => loginNote != null;

  @override
  State<ProfileCard> createState() => _ProfileCardState();
}

class _ProfileCardState extends State<ProfileCard> {
  var _testing = false;
  ProfileTest? _result;
  String? _error;

  Future<void> _test() async {
    setState(() {
      _testing = true;
      _result = null;
      _error = null;
    });
    try {
      final result = await ProfileApi(widget.scope.api, widget.scope.id).test(widget.profile.id);
      if (mounted) setState(() => _result = result);
    } on Object catch (error) {
      if (mounted) setState(() => _error = '$error');
    }
    if (mounted) setState(() => _testing = false);
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final scope = widget.scope;
    final profile = widget.profile;
    final agent = scope.id;
    final name = scope.name;
    final facts = profileFacts(agent, profile, account: widget.account);
    final useHint = widget.account != null ? '立即切换本机登录，已连接的会话随后以原对话重新连接' : '新会话默认使用此配置';
    final reads = hasTranscript(agent);
    final text = TapText.sans(11.6071, height: 17.4107, color: c.fg2);
    final warn = TapText.sans(11.1429, height: 16.7143, color: c.warning);

    Widget action(String label, String full, TapIcon icon, VoidCallback? onTap, {String? hint}) => Semantics(
      container: true,
      button: true,
      enabled: onTap != null,
      label: full,
      hint: hint,
      onTap: onTap,
      excludeSemantics: true,
      child: TapTextButton(
        label: label,
        icon: icon,
        iconSize: 14,
        size: 11.6071,
        height: hitOf(context),
        onPressed: onTap,
      ),
    );

    // 卡片主區（名稱、改了的幾項、提醒與測試結果）：點擊或用鍵盤選取就是「使用此配置」；下面那一列「测试」「编辑」各自是
    // 獨立的操作，不觸發切換。正在用的那一組不能點。
    final body = Padding(
      padding: EdgeInsets.fromLTRB(14 * k, 12 * k, 14 * k, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            spacing: 8 * k,
            children: [
              Flexible(
                child: Semantics(
                  header: true,
                  child: Text(
                    profile.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(13, height: 19.5, weight: FontWeight.w600, color: c.fg),
                  ),
                ),
              ),
              // 名稱是「默认」的也標（避免無法分辨是不是正在使用的那一組）。
              if (widget.isDefault)
                Container(
                  padding: EdgeInsets.symmetric(horizontal: 7 * k),
                  decoration: BoxDecoration(
                    color: c.brandSoft,
                    borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                  ),
                  child: Text(
                    '当前使用',
                    style: TapText.sans(10.2143, height: 18 * k, weight: FontWeight.w500, color: c.brand),
                  ),
                ),
            ],
          ),
          if (widget.isDefault) ...[
            SizedBox(height: 2 * k),
            Text(['新会话默认使用此配置。', ?widget.loginNote].join(), style: text.copyWith(color: c.mutedFg)),
          ],
          SizedBox(height: 8 * k),
          if (facts.isNotEmpty)
            Table(
              columnWidths: const {0: IntrinsicColumnWidth(), 1: FlexColumnWidth()},
              defaultVerticalAlignment: TableCellVerticalAlignment.middle,
              children: [
                for (final (index, (label, value)) in facts.indexed)
                  TableRow(
                    children: [
                      Padding(
                        padding: EdgeInsets.only(top: index == 0 ? 0 : 3 * k, right: 12 * k),
                        child: Text(label, style: text.copyWith(color: c.mutedFg)),
                      ),
                      Padding(
                        padding: EdgeInsets.only(top: index == 0 ? 0 : 3 * k),
                        child: SizedBox(
                          height: 17.4107,
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: Text(
                              value,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: label == '参数' || label == '密钥' || label == '变量'
                                  ? TapText.mono(11.1429, height: 16.7143, color: c.fg2)
                                  : text,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
              ],
            )
          else
            Text('没有改动，照 $name 自己的设置', style: text.copyWith(color: c.mutedFg)),
          if (widget.shadowed.isNotEmpty) ...[
            SizedBox(height: 8 * k),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 5 * k,
              children: [
                Padding(
                  padding: EdgeInsets.only(top: 2 * k),
                  child: TapIconView(TapIcon.circleAlert, size: 13 * k, color: c.warning),
                ),
                Expanded(
                  child: Text.rich(
                    TextSpan(
                      children: [
                        TextSpan(text: '$name 自己的设置里也有 '),
                        TextSpan(
                          text: widget.shadowed.join('、'),
                          style: TapText.mono(
                            10.2514,
                            height: 16.7143,
                            color: c.warning,
                          ).copyWith(backgroundColor: c.muted),
                        ),
                        const TextSpan(text: '，会用那边的值，这里设的不生效'),
                      ],
                    ),
                    style: warn,
                  ),
                ),
              ],
            ),
          ],
          if (_testing) ...[SizedBox(height: 8 * k), TestRunning(reads ? '正在查询连接状态与可用模型…' : '正在尝试启动…')],
          if (_result case final result?) ...[SizedBox(height: 8 * k), TestLine(result: result)],
          if (_error case final error?) ...[SizedBox(height: 8 * k), TestFailed(error)],
          if (widget.failure case final failure?) ...[SizedBox(height: 8 * k), FormError('切换失败：$failure')],
        ],
      ),
    );
    final main = widget.isDefault
        ? Semantics(container: true, label: '配置「${profile.name}」，当前使用', child: body)
        : FocusTap(
            onTap: widget.onUse ?? () {},
            enabled: widget.onUse != null,
            radius: TapSizes.radiusLg * k,
            unit: k,
            child: Semantics(
              container: true,
              button: true,
              enabled: widget.onUse != null,
              label: '使用配置「${profile.name}」',
              hint: useHint,
              onTap: widget.onUse,
              child: MouseRegion(
                cursor: widget.onUse != null ? SystemMouseCursors.click : MouseCursor.defer,
                child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: widget.onUse, child: body),
              ),
            ),
          );

    return Container(
      decoration: BoxDecoration(
        color: c.surface,
        border: Border.all(color: widget.isDefault ? mix(c.brand, 0.45, c.border) : c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
      ).shadowed(TapTheme.of(context).shadows.cardShadow, TapTheme.of(context).shadows.cardInset, scale: k),
      child: Column(
        mainAxisSize: widget.fill ? MainAxisSize.max : MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          main,
          if (widget.fill) const Spacer(),
          Padding(
            padding: EdgeInsets.fromLTRB(14 * k, 0, 14 * k, 8 * k),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(height: 8 * k),
                Container(
                  padding: EdgeInsets.only(top: 4 * k),
                  decoration: BoxDecoration(
                    border: Border(
                      top: BorderSide(color: c.border, width: k),
                    ),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    spacing: 2 * k,
                    children: [
                      if (!widget.isDefault || widget.useAgain)
                        action(
                          widget.switching ? '正在切换…' : '使用此配置',
                          '使用此配置「${profile.name}」',
                          TapIcon.circleCheck,
                          widget.onUse,
                          hint: useHint,
                        ),
                      if (widget.testable)
                        action(
                          '测试',
                          '测试配置「${profile.name}」',
                          TapIcon.flaskConical,
                          _testing ? null : _test,
                          hint: reads ? '查询这一组的连接状态与可用模型，不发送任何内容' : '用这一组尝试启动',
                        ),
                      action('编辑', '编辑配置「${profile.name}」', TapIcon.pencil, widget.onEdit),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 最後一張「新增配置」（`.profile-card.is-new`）：虛線的框、品牌色的字，後面一句灰色的例子（放不下就換到下一行）。
class _NewCard extends StatefulWidget {
  const _NewCard({required this.onTap});

  final VoidCallback onTap;

  @override
  State<_NewCard> createState() => _NewCardState();
}

class _NewCardState extends State<_NewCard> {
  var _hot = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return FocusTap(
      onTap: widget.onTap,
      radius: TapSizes.radiusLg * k,
      unit: k,
      child: Semantics(
        container: true,
        button: true,
        label: '新增配置',
        hint: '例如官方订阅、中转站、其他模型供应商',
        onTap: widget.onTap,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hot = true),
          onExit: (_) => setState(() => _hot = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTap,
            child: CustomPaint(
              painter: _Dashed(
                color: c.border,
                width: k,
                radius: TapSizes.radiusLg * k,
                fill: _hot ? c.brandSoft : null,
              ),
              child: Padding(
                padding: EdgeInsets.symmetric(vertical: 12 * k + k, horizontal: 14 * k + k),
                child: Wrap(
                  alignment: WrapAlignment.center,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 8 * k,
                  runSpacing: 2 * k,
                  children: [
                    TapIconView(TapIcon.plus, size: 18 * k, color: c.brand),
                    Text(
                      '新增配置',
                      style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w500, color: c.brand),
                    ),
                    Text('例如官方订阅、中转站、其他模型供应商', style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg)),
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

/// 虛線的圓角框（CSS 的 `border-style: dashed`：一段約 3 倍線寬、間隔一樣）。
class _Dashed extends CustomPainter {
  const _Dashed({required this.color, required this.width, required this.radius, this.fill});

  final Color color;
  final double width;
  final double radius;
  final Color? fill;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = RRect.fromRectAndRadius(
      (Offset.zero & size).deflate(width / 2),
      Radius.circular(innerRadius(radius, width / 2)),
    );
    if (fill != null) canvas.drawRRect(rect, Paint()..color = fill!);
    final pen = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = width;
    final dash = 3 * width;
    for (final PathMetric metric in (Path()..addRRect(rect)).computeMetrics()) {
      // 整圈分成偶數段，接頭不會有半截。
      final count = math.max(2, (metric.length / (dash * 2)).round()) * 2;
      final step = metric.length / count;
      for (var index = 0; index < count; index += 2) {
        canvas.drawPath(metric.extractPath(index * step, (index + 1) * step), pen);
      }
    }
  }

  @override
  bool shouldRepaint(_Dashed old) =>
      old.color != color || old.width != width || old.radius != radius || old.fill != fill;
}
