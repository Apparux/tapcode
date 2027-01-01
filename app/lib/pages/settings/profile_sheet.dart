// 編輯一組配置（設定 → Agent → 某個 CLI → 多组配置 → 某一組；web/src/ProfileSheet.tsx）：分成幾段——名稱；連線（API
// 地址、密鑰、代理，直接填，背後就是那幾個環境變數）與「测试连接」（用正在填的這些實際查一次）；新會話的預設（模型、
// 思考強度、審批模式，只有接好的 CLI）；模型對應與開關（Claude Code）；其他環境變數一列一個（名稱｜值，可以整段貼上）；
// 啟動參數；最後是使用此配置與刪除。改了就存（沒有「保存」鍵）：打字的離開輸入框或按回車存，選的、切的、加減一列馬上存，
// 離開這一頁時還沒存的也存；狀態寫在頁頭（與設定檔的小頁同一種，存好可撤銷、失敗可重試）。新增的那一組第一次存時才建立。
// 這一頁是設定裡的第三層（電腦在右邊那一欄、手機推入一頁），不是對話框。樣式照 web/src/agents.css 的「編輯一組配置的
// 面板」，數字照 app/tool/spec/agent-sub1.mjs 量的。
import 'dart:async';
import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../api/models.dart' show AgentModels, Json;
import '../../cli/doc_parts.dart' show DocSectionTitle;
import '../../cli/index.dart';
import '../../logic/agent_launch.dart';
import '../../logic/agent_profiles.dart';
import '../../state/auto_save.dart';
import '../../theme/theme.dart';
import '../../ui/agent_pages.dart' show CardFrame, SaveStatus, SettingsLoading, setX;
import '../../ui/context_menu.dart';
import '../../ui/controls.dart';
import '../../ui/cursor_blink.dart';
import '../../ui/form.dart' show cssPx, hitOf;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/secret_eye.dart';
import '../../ui/tap_select.dart';
import '../../ui/theme_part.dart';
import '../../ui/ui_scale.dart';
import 'account_switch.dart' show AccountApi;
import 'agent_scope.dart';
import '../../platform/text_input.dart';
import 'parts.dart' show IconSquare, SettingsSeg;
import 'settings.dart' show SettingsScroll, SplitLevels, closeLevel, openLevel;

/// 設定 → Agent 的幾組配置的請求（web/src/agentLaunch.ts 的 profileApi 與 checkApi.test、testDraft）。
class ProfileApi {
  const ProfileApi(this.api, this.agent);

  final Api api;
  final String agent;

  String get _base => '${agentPath(agent)}/profiles';
  String _path(String id) => '$_base/${Uri.encodeComponent(id)}';

  Future<Profile> get(String id) async => Profile.fromJson(await api.get<Json>(_path(id)));

  /// 新增一組，傳回後端給的 ID 與更新後的 CLI。
  Future<({String id, Json agent})> add(Profile profile) async {
    final result = await api.post<Json>(_base, profile.toJson());
    return (id: '${result['id'] ?? ''}', agent: (result['agent'] as Map).cast<String, dynamic>());
  }

  Future<Json> update(String id, Profile profile) => api.put<Json>(_path(id), profile.toJson());
  Future<Json> remove(String id) => api.delete<Json>(_path(id));
  Future<Json> setDefault(String id) => api.put<Json>('${_path(id)}/default');

  /// 正在運行的會話一起換成這一組：後端全部記下、排定，傳回每個會話的結果（`sessions`）。
  Future<Json> apply(String id) => api.post<Json>('${_path(id)}/apply');

  /// 用存著的那一組查一次連線狀態與可用模型（不送任何內容給模型）。
  Future<ProfileTest> test(String id) async => ProfileTest.fromJson(await api.post<Json>('${_path(id)}/test'));

  /// 編輯中還沒保存的配置先試一次（不存）。
  Future<ProfileTest> testDraft(Profile profile) async =>
      ProfileTest.fromJson(await api.post<Json>('${agentPath(agent)}/test', profile.toJson()));
}

/// 打開編輯配置的一頁（設定裡的下一層）；[id] 沒有是新增一組。
Future<void> openProfilePage(BuildContext context, {required AgentScope scope, String? id}) {
  final name = agentProfiles(scope.agent.json).where((item) => item.id == id).firstOrNull?.name;
  return openLevel(
    context,
    title: id != null ? (name ?? '配置') : '新增配置',
    back: '多组配置',
    builder: (_) => ProfilePage(scope: scope, id: id),
  );
}

/// 一列環境變數（編輯中；[id] 只是畫面上的鍵）。
class EnvRowData {
  EnvRowData([this.name = '', this.value = '']) : id = ++_rowId;

  static var _rowId = 0;

  final int id;
  String name;
  String value;
}

/// 一組配置改了就存：新增的那一組第一次存時建立，之後整份換掉；存好可以撤銷（換回存之前的那一份），存不進去可以照同一份
/// 再存一次。填寫有誤（沒寫名稱、環境變數重複）時原因寫在狀態列，不存。
class ProfileSaver extends ChangeNotifier implements AutoSave {
  ProfileSaver(this._api, this.id, {required this.onAgent, required this.onRestore});

  final ProfileApi _api;

  /// 新增的那一組建立之前是 null。
  String? id;

  /// 存好了：後端回的 CLI（換進清單）。
  final void Function(Json agent) onAgent;

  /// 撤銷存好了：畫面上的草稿換回存之前的那一份。
  final void Function(Profile profile) onRestore;

  /// 存進去的那一份（讀到的或最後存的；新增的那一組建立之前是 null）。
  Profile? saved;

  @override
  var saving = false;

  @override
  int? savedAt;

  @override
  String? error;

  Profile? _failed;
  Profile? _queued;
  ({Profile before, Profile after})? _undo;
  var _disposed = false;
  final _waiters = <Completer<void>>[];

  @override
  bool get canRetry => error != null && _failed != null;

  @override
  bool get canUndo => _undo != null && !saving;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// 填寫有誤的原因（null 是已改好）：寫在狀態列，不重試。
  void problem(String? text) {
    if (error == text && _failed == null) return;
    error = text;
    _failed = null;
    _notify();
  }

  /// 存一份；正在存時記下最新的那一份，存完再存。
  Future<bool> save(Profile next, {bool undoing = false}) async {
    if (saving) {
      _queued = next;
      return true;
    }
    final before = saved;
    saving = true;
    error = null;
    _failed = null;
    _notify();
    var ok = false;
    try {
      final current = id;
      if (current == null) {
        final created = await _api.add(next);
        id = created.id;
        onAgent(created.agent);
      } else {
        onAgent(await _api.update(current, next));
      }
      saved = next;
      // 新建的那一次不能撤銷（撤銷會是刪掉，放在頁尾的「删除」）；撤銷存好的那一次也不能再撤銷。
      _undo = before == null || undoing ? null : (before: before, after: next);
      savedAt = DateTime.now().millisecondsSinceEpoch;
      ok = true;
    } on Object catch (failure) {
      error = '保存失败：$failure';
      _failed = next;
    }
    saving = false;
    _notify();
    final queued = _queued;
    _queued = null;
    // 離開這一頁之後也存完（新增的那一組建立中又改了，改的那一份照樣存進同一組）。
    if (queued != null) return save(queued);
    for (final waiter in _waiters) {
      waiter.complete();
    }
    _waiters.clear();
    return ok;
  }

  /// 正在存的（連同排著的）都存完。
  Future<void> settled() {
    if (!saving) return Future.value();
    final waiter = Completer<void>();
    _waiters.add(waiter);
    return waiter.future;
  }

  @override
  Future<bool> retry() {
    final failed = _failed;
    return failed == null ? Future.value(false) : save(failed);
  }

  @override
  void undo() {
    final step = _undo;
    if (step == null || saving) return;
    _undo = null;
    unawaited(
      save(step.before, undoing: true).then((ok) {
        if (ok && !_disposed) onRestore(step.before);
      }),
    );
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// 頁面裡的輸入框離開或按回車時存（[ProfileInput] 照它找到這一頁）。
class _ProfileCommit extends InheritedWidget {
  const _ProfileCommit({required this.commit, required super.child});

  final VoidCallback commit;

  static VoidCallback? of(BuildContext context) => context.getInheritedWidgetOfExactType<_ProfileCommit>()?.commit;

  @override
  bool updateShouldNotify(_ProfileCommit old) => false;
}

class ProfilePage extends StatefulWidget {
  const ProfilePage({super.key, required this.scope, this.id});

  final AgentScope scope;

  /// 沒有是新增一組。
  final String? id;

  @override
  State<ProfilePage> createState() => _ProfilePageState();
}

class _ProfilePageState extends State<ProfilePage> {
  AgentScope get scope => widget.scope;
  String get agent => scope.id;
  late final _api = ProfileApi(scope.api, agent);
  late final _saver = ProfileSaver(_api, widget.id, onAgent: scope.putAgent, onRestore: _restore);

  /// 這一組的 ID（新增的那一組第一次存好之後才有）。
  String? get _id => _saver.id;

  // 草稿（讀到之前是 null）。
  var _ready = false;
  String? _loadError;
  var _name = '';
  var _env = <EnvRowData>[];
  var _args = '';
  var _model = '';
  var _effort = '';
  var _mode = '';

  /// 綁定的帳號（空的是不綁定）。後端不能立即換帳號時不顯示，存的時候照讀到的原樣送回，不會清掉。
  var _account = '';

  /// 已收錄的帳號（讀到之前是 null）與讀不到的原因。
  List<AgentAccount>? _accounts;
  String? _accountsError;

  var _confirm = false;
  var _removing = false;
  String? _removeError;
  var _testing = false;
  ProfileTest? _test;
  String? _testError;

  /// 存進去的那一份的快照（跟現在填的一樣就不存）。
  var _savedSnapshot = '';

  /// 模型欄位的建議照 CLI 自己的模型清單時（Codex）才讀。
  AgentModels? _models;

  @override
  void initState() {
    super.initState();
    if (widget.id == null) {
      _ready = true;
      _savedSnapshot = _snapshot();
    } else {
      unawaited(_load());
    }
    if (scope.cli?.profile?.listsModels ?? false) unawaited(_loadModels());
    if (scope.switchesAccounts) unawaited(_loadAccounts());
  }

  @override
  void dispose() {
    // 離開這一頁時還沒存的（打到一半直接返回）也存；存好照樣換進清單。
    if (_ready && !_removing && _snapshot() != _savedSnapshot) {
      final profile = _profile();
      if (profile.problem == null) unawaited(_saver.save(profile.profile!));
    }
    _saver.dispose();
    super.dispose();
  }

  String _snapshot() {
    final env = [
      for (final item in _env)
        if (item.name.trim().isNotEmpty || item.value.isNotEmpty) '${item.name.trim()}=${item.value}',
    ].join('\u0000');
    return '$_name\u0001$_args\u0001$_model\u0001$_effort\u0001$_mode\u0001$_account\u0001$env';
  }

  Future<void> _loadAccounts() async {
    try {
      final list = await AccountApi(scope.api, agent).list();
      if (mounted) setState(() => _accounts = list);
    } on Object catch (error) {
      if (mounted) setState(() => _accountsError = '$error');
    }
  }

  Future<void> _load() async {
    try {
      final profile = await _api.get(widget.id!);
      if (!mounted) return;
      setState(() {
        _fill(profile);
        _saver.saved = profile;
        _ready = true;
        _savedSnapshot = _snapshot();
      });
    } on Object catch (error) {
      if (mounted) setState(() => _loadError = '$error');
    }
  }

  void _fill(Profile profile) {
    _name = profile.name;
    _env = [for (final item in profile.env) EnvRowData(item.name, item.value)];
    _args = argsText(profile.args);
    _model = profile.model ?? '';
    _effort = profile.effort ?? '';
    _mode = profile.mode ?? '';
    _account = profile.accountId ?? '';
  }

  /// 撤銷存好了：畫面換回存之前的那一份。
  void _restore(Profile profile) {
    if (!mounted) return;
    setState(() {
      _fill(profile);
      _savedSnapshot = _snapshot();
    });
  }

  Future<void> _loadModels() async {
    try {
      final list = AgentModels.fromJson(await scope.api.get<Json>('${scope.path}/models'));
      if (mounted) setState(() => _models = list);
    } on Object catch (_) {
      // 讀不到清單就沒有建議，照樣可以自己打。
    }
  }

  /// 照現在填的做出要送的配置；寫錯了說明是哪裡（不送）。
  ({Profile? profile, String? problem}) _profile() {
    final options = hasStartOptions(agent);
    String? problem;
    final env = <EnvVar>[];
    final seen = <String>{};
    for (final item in _env) {
      final name = item.name.trim();
      if (name.isEmpty && item.value.trim().isEmpty) continue;
      if (name.isEmpty) {
        problem = '有一个环境变量未填写名称';
        break;
      }
      if (!seen.add(name)) {
        problem = '环境变量 $name 重复';
        break;
      }
      env.add((name: name, value: item.value));
    }
    final args = parseArgs(_args);
    problem ??= args.error;
    if (problem == null && _name.trim().isEmpty) problem = '请输入配置名称';
    if (problem != null) return (profile: null, problem: problem);
    String? set(String value) => value.isEmpty ? null : value;
    return (
      profile: Profile(
        name: _name.trim(),
        env: env,
        args: args.args,
        model: options ? set(_model.trim()) : null,
        effort: options ? set(_effort) : null,
        mode: options ? set(_mode) : null,
        accountId: set(_account),
      ),
      problem: null,
    );
  }

  /// 存一次：跟存進去的一樣就不存；填寫有誤時把原因寫在狀態列。
  void _commit() {
    if (!_ready || _removing || !mounted) return;
    final snapshot = _snapshot();
    if (snapshot == _savedSnapshot) {
      // 改回存進去的樣子：之前寫的填寫有誤一併收起。
      if (!_saver.canRetry) _saver.problem(null);
      return;
    }
    final built = _profile();
    if (built.problem != null) {
      _saver.problem(built.problem);
      return;
    }
    _savedSnapshot = snapshot;
    unawaited(
      _saver.save(built.profile!).then((_) {
        if (mounted) setState(() {});
      }),
    );
  }

  /// 選的、切的、加減一列：改了馬上存。
  void _set(VoidCallback change) {
    setState(change);
    _commit();
  }

  /// 「使用此配置」：先存好正在改的，回到多組配置頁，交給它照卡片上的那一條路切換（切換、失敗提示、一鍵切換正在運行的
  /// 會話）；那一頁正在切換或送出中時不接，避免預設與後端排定不一致。存不進去或填寫有誤時
  /// 留在這一頁，原因寫在狀態列。
  Future<void> _makeDefault() async {
    _commit();
    await _saver.settled();
    final id = _id;
    if (!mounted || id == null || _saver.error != null) return;
    scope.requestUse(id);
    closeLevel(context);
  }

  Future<void> _remove() async {
    final id = _id;
    if (id == null) return;
    setState(() {
      _removing = true;
      _removeError = null;
    });
    try {
      scope.putAgent(await _api.remove(id));
      if (mounted) closeLevel(context);
    } on Object catch (error) {
      if (mounted) {
        setState(() {
          _removing = false;
          _removeError = '删除失败：$error';
        });
      }
    }
  }

  Future<void> _runTest() async {
    final built = _profile();
    if (built.problem != null) {
      _saver.problem(built.problem);
      return;
    }
    setState(() {
      _testing = true;
      _test = null;
      _testError = null;
    });
    try {
      final result = await _api.testDraft(built.profile!);
      if (mounted) setState(() => _test = result);
    } on Object catch (error) {
      if (mounted) setState(() => _testError = '$error');
    }
    if (mounted) setState(() => _testing = false);
  }

  /// 存著的這一組綁了帳號，而且後端能立即換帳號。
  bool get _boundAccount => scope.switchesAccounts && _saver.saved?.accountId != null;

  bool get _isDefault => _id != null && _id == scope.agent.defaultProfile;

  /// 放「使用此配置」：已建立，而且不是正在用的那一組，或綁了帳號（正在用的那一組也能再換一次帳號）。
  bool get _usable => _id != null && (!_isDefault || _boundAccount);

  /// 放「删除」：已建立，而且不是唯一的那一組。
  bool get _removable => _id != null && agentProfiles(scope.agent.json).length > 1;

  /// 「账号」：選一個已收錄的帳號或不綁定。
  Widget _accountGroup() {
    final list = _accounts;
    final known = list?.any((item) => item.id == _account) ?? false;
    return ProfileGroup(
      legend: '账号',
      children: [
        ProfileField(
          label: '登录账号',
          child: ProfileSelect(
            label: '登录账号',
            value: _account,
            options: [
              ('', '不绑定'),
              for (final item in list ?? const <AgentAccount>[])
                (item.id, item.active ? '${item.name}（当前登录）' : item.name),
              if (_account.isNotEmpty && !known) (_account, list == null ? '正在读取账号…' : '未收录的账号'),
            ],
            onChanged: (value) => _set(() => _account = value),
          ),
        ),
        if (_accountsError case final error?)
          ProfileHint('无法读取账号：$error')
        else if (list != null && list.isEmpty)
          const ProfileHint('尚未收录账号。'),
        const ProfileHint('不绑定时沿用当前登录。绑定后，点击「使用此配置」将立即切换本机登录；已连接的会话在各自这一轮结束后以原对话重新连接，休眠和已停止的会话下次启动时使用该账号。'),
      ],
    );
  }

  /// 選的、切的環境變數（開關、移除、添加）：馬上存。
  void _setEnv(List<EnvRowData> env) => _set(() => _env = env);

  /// 打字改的環境變數（連線那幾欄）：離開輸入框時才存。
  void _typeEnv(List<EnvRowData> env) => setState(() => _env = env);

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: scope,
    builder: (context, _) {
      final k = cssPx(context);
      final desktop = SplitLevels.of(context) != null;
      if (!_ready) {
        return Padding(
          padding: EdgeInsets.fromLTRB(22 * k, 12 * k, 22 * k, 32 * k),
          child: _loadError != null ? FormError(_loadError!) : const SettingsLoading(),
        );
      }
      final body = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 18 * k,
        children: [
          // 頁頭的保存狀態（電腦吸在路徑那一列右邊，手機吸在標題列下面）。
          SaveStatus(doc: _saver),
          ..._sections(context),
        ],
      );
      final page = CallbackShortcuts(
        bindings: {
          // ⌘S／Ctrl+S：不用等離開輸入框，現在就存。
          const SingleActivator(LogicalKeyboardKey.keyS, meta: true): _commit,
          const SingleActivator(LogicalKeyboardKey.keyS, control: true): _commit,
        },
        child: _ProfileCommit(
          commit: _commit,
          child: DefaultTextStyle.merge(
            style: const TextStyle(leadingDistribution: TextLeadingDistribution.even),
            child: _ShadowSource(file: scope.cli?.shadowsEnv, cli: scope.cli?.name ?? '', child: body),
          ),
        ),
      );
      // 電腦上右邊那一欄自己會捲；手機上這一頁自己捲。
      return desktop ? page : SettingsScroll(child: page);
    },
  );

  List<Widget> _sections(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final cli = scope.cli;
    final config = scope.current;
    final options = hasStartOptions(agent);
    final fields = connectionFields(agent);
    final models = modelFields(agent);
    final switches = agentSwitches(agent);
    // 欄位管的那幾個名稱（連線、模型對應、開關）：下面的「其他环境变量」不再列它們。
    final managed = {
      for (final item in [...fields, ...models])
        for (final name in item.names) name.name,
      for (final item in switches) item.name,
    };
    // 會被 CLI 自己的設定蓋過的變數（Claude Code 的 settings.json env）。
    final shadowed = shadowedBy(config, agent, [for (final item in _env) item.name]).map((name) => name.trim()).toSet();
    // 「当前：…」：CLI 自己的設定裡這一項現在是什麼。
    String? now(String id) {
      final value = currentValue(config, id);
      return value == null || value.isEmpty ? null : value;
    }

    String placeholder(ConnectionField item) {
      final value = switch (item.id) {
        'key' => now('auth'),
        'url' => now('endpoint') ?? ((cli?.profile?.providers ?? false) ? now('provider') : null),
        'proxy' => now('proxy') ?? (config != null ? '不走代理' : null),
        _ => now(item.id),
      };
      return value != null ? '当前：$value' : item.placeholder;
    }

    final inheritedEnv = currentEnv(config);
    final others = [
      for (final item in _env)
        if (!managed.contains(item.name.trim())) item,
    ];
    final suggestions = modelSuggestions(agent, [
      if (cli?.profile?.listsModels ?? false)
        for (final item in cli?.options?.models(_models) ?? const []) (value: item.value, label: item.label),
    ]);
    final follow = '跟随 ${scope.name}';
    final available = scope.agent.available;
    return [
      ProfileGroup(
        children: [
          ProfileField(
            label: '名称',
            hint: _id == null ? '填写名称后即创建此配置，之后的更改自动保存。' : null,
            child: ProfileInput(
              label: '名称',
              value: _name,
              mono: false,
              maxLength: 30,
              autofocus: widget.id == null && !UiScale.touchOf(context),
              placeholder: '例如 官方订阅、中转站、DeepSeek',
              onChanged: (value) => setState(() => _name = value),
            ),
          ),
        ],
      ),
      if (scope.switchesAccounts) _accountGroup(),
      ProfileGroup(
        legend: '连线',
        children: [
          if ((cli?.profile?.providers ?? false) && config != null)
            _ProviderSelect(
              config: config,
              value: argsProvider(_args),
              onChanged: (provider) => _set(() => _args = withProvider(_args, provider)),
            ),
          for (final item in fields)
            _ConnectionInput(
              key: ValueKey('field:${item.id}'),
              field: item,
              placeholder: placeholder(item),
              shadowed: shadowed,
              env: _env,
              onEnv: _setEnv,
              onType: _typeEnv,
            ),
          if (cli?.profile?.connectionNote case final note?) ProfileHint(note),
          // 用正在填的這些實際查一次（不存、不送內容給模型）；結果寫在按鈕下面。
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 8 * k,
            children: [
              Semantics(
                hint: available ? '使用正在填写的设置查询连接状态与可用模型，不发送任何内容' : '执行机器上未找到此 CLI',
                child: TapButton(
                  label: '测试连接',
                  icon: TapIcon.flaskConical,
                  iconSize: 14,
                  gap: 6,
                  busy: _testing,
                  onPressed: _testing || _removing || !available ? null : _runTest,
                ),
              ),
              if (_testing)
                TestRunning(options ? '正在查询连接状态与可用模型…' : '正在尝试启动…')
              else if (_test != null)
                TestLine(result: _test!)
              else if (_testError != null)
                TestFailed(_testError!),
            ],
          ),
        ],
      ),
      if (options)
        ProfileGroup(
          legend: '新会话默认',
          children: [
            ProfileField(
              label: '模型',
              child: Stack(
                alignment: Alignment.centerRight,
                children: [
                  ProfileInput(
                    label: '模型',
                    value: _model,
                    placeholder: now('model') != null ? '当前：${now('model')}' : follow,
                    onChanged: (value) => setState(() => _model = value),
                  ),
                  // 網頁端是輸入框的建議清單（datalist）：這裡點輸入框右邊的箭頭列出來。
                  if (suggestions.isNotEmpty)
                    Positioned(
                      right: 5 * k,
                      child: Builder(
                        builder: (context) => IconSquare(
                          icon: TapIcon.chevronDown,
                          label: '模型的建议',
                          size: 26 * k,
                          glyph: 15,
                          onTap: () {
                            final rect = overlayRect(context);
                            showContextMenu(
                              context,
                              x: rect.left,
                              y: rect.bottom + 4,
                              flipY: rect.top - 4,
                              dropdown: true,
                              items: [
                                for (final item in suggestions)
                                  MenuEntry(
                                    id: item.value,
                                    label: item.label == item.value ? item.value : '${item.value} · ${item.label}',
                                    icon: item.value == _model ? TapIcon.check : TapIcon.circle,
                                    run: () => _set(() => _model = item.value),
                                  ),
                              ],
                            );
                          },
                        ),
                      ),
                    ),
                ],
              ),
            ),
            ProfileField(
              label: '思考强度',
              child: ProfileSelect(
                label: '思考强度',
                value: _effort,
                options: [
                  ('', now('effort') != null ? '当前：${now('effort')}' : follow),
                  for (final item in effortChoices(agent)) (item.value, item.label),
                ],
                onChanged: (value) => _set(() => _effort = value),
              ),
            ),
            ProfileField(
              label: '审批模式',
              child: ProfileSelect(
                label: '审批模式',
                value: _mode,
                options: [('', follow), for (final item in modeChoices(agent)) (item.value, item.label)],
                onChanged: (value) => _set(() => _mode = value),
              ),
            ),
            const ProfileHint('仅作为新会话的默认值；新会话页另有选择或恢复已有对话时，以那些设置为准。'),
          ],
        ),
      if (models.isNotEmpty)
        ProfileGroup(
          legend: '模型对应',
          children: [
            for (final item in models)
              _ConnectionInput(
                key: ValueKey('model:${item.id}'),
                field: item,
                placeholder: placeholder(item),
                shadowed: shadowed,
                env: _env,
                onEnv: _setEnv,
                onType: _typeEnv,
              ),
            const ProfileHint('连接中转站或其他供应商时，将 /model 中的 opus、sonnet、haiku、fable 对应至其模型名称。'),
          ],
        ),
      if (switches.isNotEmpty)
        ProfileGroup(
          legend: '选项',
          children: [
            for (final item in switches)
              _SwitchField(
                key: ValueKey('switch:${item.name}'),
                item: item,
                env: _env,
                inherited: inheritedEnv.where((entry) => entry.name == item.name).firstOrNull?.value,
                shadowed: shadowed.contains(item.name),
                onEnv: _setEnv,
              ),
          ],
        ),
      ProfileGroup(
        legend: fields.length > 1 ? '其他环境变量' : '环境变量',
        children: [
          if (others.isNotEmpty)
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 6 * k,
              children: [
                for (final item in others)
                  EnvRow(
                    key: ValueKey('env:${item.id}'),
                    row: item,
                    shadowed: shadowed.contains(item.name.trim()),
                    onName: (value) => setState(() => item.name = value),
                    onValue: (value) => setState(() => item.value = value),
                    onRemove: () => _setEnv([
                      for (final entry in _env)
                        if (entry.id != item.id) entry,
                    ]),
                  ),
              ],
            ),
          EnvAdd(env: _env, onEnv: _setEnv),
          const ProfileHint('PATH、HOME、TERM 等由 Tap-Code 设置的变量不可修改；值加密保存在执行机器上。'),
        ],
      ),
      ProfileGroup(
        legend: '启动参数',
        children: [
          ProfileInput(
            label: '启动参数',
            value: _args,
            area: true,
            rows: math.min(6, math.max(2, _args.split('\n').length + 1)),
            placeholder: cli?.profile?.argsPlaceholder ?? '--model gemini-2.5-pro',
            onChanged: (value) => setState(() => _args = value),
          ),
          ProfileHint('按终端中的写法填写，每行一组；${options ? '置于 Tap-Code 自身的参数之前' : '置于命令之后'}。'),
        ],
      ),
      // 已建立的一組：使用此配置、删除放在最後。
      if (_usable || _removable)
        CardFrame(
          clip: true,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_usable)
                _ManageRow(
                  // 跟多組配置頁卡片上的「使用此配置」同一個值（defaultProfile）；綁了帳號時同樣立即換帳號。
                  label: '使用此配置',
                  icon: TapIcon.star,
                  note: _boundAccount ? '立即切换本机登录，新会话默认使用此配置。' : '新会话默认使用此配置。',
                  color: c.brand,
                  onTap: _removing ? null : () => unawaited(_makeDefault()),
                ),
              if (_usable && _removable) Container(height: k, color: c.border),
              if (_removable)
                if (_confirm)
                  Semantics(
                    container: true,
                    label: '确认删除',
                    explicitChildNodes: true,
                    child: Container(
                      constraints: BoxConstraints(minHeight: 46 * k),
                      padding: EdgeInsets.symmetric(vertical: 8 * k, horizontal: 14 * k),
                      child: Row(
                        spacing: 8 * k,
                        children: [
                          Expanded(
                            child: Text(
                              '删除「$_name」？使用此配置的会话在恢复或重新连接时将改用默认配置。',
                              style: TapText.sans(11.6071, height: 17.4107, color: c.fg2),
                            ),
                          ),
                          TapButton(label: '取消', small: true, onPressed: () => setState(() => _confirm = false)),
                          _ArmedDanger(label: '删除', busy: _removing, onPressed: _removing ? null : _remove),
                        ],
                      ),
                    ),
                  )
                else
                  _ManageRow(
                    label: '删除',
                    icon: TapIcon.trash2,
                    color: c.destructive,
                    onTap: _removing ? null : () => setState(() => _confirm = true),
                  ),
            ],
          ),
        ),
      if (_removeError case final error?) FormError(error),
    ];
  }
}

/// 會蓋過配置的環境變數寫在 CLI 的哪個設定檔（適配器的 `shadowsEnv`）。
class _ShadowSource extends InheritedWidget {
  const _ShadowSource({required this.file, required this.cli, required super.child});

  final String? file;
  final String cli;

  static _ShadowSource? of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<_ShadowSource>();

  @override
  bool updateShouldNotify(_ShadowSource old) => old.file != file || old.cli != cli;
}

/// 這個變數 CLI 自己的設定裡也有，會用那邊的值（`.profile-shadow`）。
class _ShadowNote extends StatelessWidget {
  const _ShadowNote(this.name);

  final String name;

  @override
  Widget build(BuildContext context) {
    final source = _ShadowSource.of(context);
    final file = source?.file;
    if (source == null || file == null) return const SizedBox.shrink();
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 5 * k,
      children: [
        Padding(
          padding: EdgeInsets.only(top: 2 * k),
          child: TapIconView(TapIcon.circleAlert, size: 12 * k, color: c.warning),
        ),
        Expanded(
          child: Text(
            '$file 里也设了 $name，${source.cli} 会用那边的值，这里的不生效',
            style: TapText.sans(10.6786, height: 16.0179, color: c.warning),
          ),
        ),
      ],
    );
  }
}

/// 一段：小標題寫在卡片上面（與 CLI 設定小頁、「设置」各頁的分組同一種），欄位放在卡片裡、間隔 12；沒有標題的一段
/// 只有卡片（最上面的名稱）。
class ProfileGroup extends StatelessWidget {
  const ProfileGroup({super.key, this.legend, required this.children});

  final String? legend;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (legend != null) DocSectionTitle(legend!),
        CardFrame(
          padding: EdgeInsets.all(setX * k),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 12 * k, children: children),
        ),
      ],
    );
  }
}

/// 表單夠不夠寬（網頁端 `@media (max-width: 520px)` 以下欄位上下排）。
bool _stacked(BuildContext context) => MediaQuery.sizeOf(context).width <= 520 * cssPx(context);

/// 一個欄位（`.profile-field`）：左邊名稱（6.5em）、右邊輸入，說明在輸入的下面；窄的時候上下排。
class ProfileField extends StatelessWidget {
  const ProfileField({super.key, required this.label, required this.child, this.hint});

  final String label;
  final Widget child;
  final String? hint;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final name = ExcludeSemantics(
      child: Text(label, style: TapText.sans(12.0714, height: 18.1071, color: c.fg2)),
    );
    if (_stacked(context)) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 4 * k,
        children: [name, child, if (hint != null) ProfileHint(hint!)],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 4 * k,
      children: [
        // 名稱對齊第一個控件的中線（底下還有一列時不浮在兩列中間）。
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 12 * k,
          children: [
            SizedBox(
              width: 91 * k,
              child: Padding(
                padding: EdgeInsets.only(top: math.max(0.0, (tapSelectHeight(context) - 18.1071) / 2)),
                child: name,
              ),
            ),
            Expanded(child: child),
          ],
        ),
        if (hint != null)
          Padding(
            padding: EdgeInsets.only(left: 103 * k),
            child: ProfileHint(hint!),
          ),
      ],
    );
  }
}

/// 說明的小字（`.profile-hint`）：12×縮放、行高 1.5、灰。
class ProfileHint extends StatelessWidget {
  const ProfileHint(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) =>
      Text(text, style: TapText.sans(11.1429, height: 16.7143, color: TapTheme.colorsOf(context).mutedFg));
}

/// 背後是哪個環境變數（`.profile-var`）：等寬、11×縮放、灰。
class _VarName extends StatelessWidget {
  const _VarName(this.name);

  final String name;

  @override
  Widget build(BuildContext context) =>
      Text(name, style: TapText.mono(10.2143, height: 15.3214, color: TapTheme.colorsOf(context).mutedFg));
}

/// 表單的輸入框（`.profile-field > input`、`.profile-input input`、`.env-name`）：36 高、左右 10、1 的框、圓角 8，字是
/// 14×縮放；聚焦時框變品牌色、外面一圈淡的光暈。[area] 是多行的（`.agent-launch-text`：等寬 12.5×縮放、行高 1.6、
/// 至少 72 高）。打字就交出去（表單按「保存」才送），外面的值換了（選了供應者改到啟動參數）就跟著換。
class ProfileInput extends StatefulWidget {
  const ProfileInput({
    super.key,
    required this.label,
    required this.value,
    required this.onChanged,
    this.placeholder,
    this.mono = true,
    this.maxLength,
    this.autofocus = false,
    this.area = false,
    this.rows = 2,
    this.noSpaces = false,
    this.capitals = false,
    this.secret = false,
  });

  final String label;
  final String value;
  final ValueChanged<String> onChanged;

  /// 金鑰：預設遮起來，右側的眼睛點擊才露出原文（只用於單行）。
  final bool secret;
  final String? placeholder;
  final bool mono;
  final int? maxLength;
  final bool autofocus;
  final bool area;

  /// 多行時至少幾行高。
  final int rows;

  /// 不收空白（環境變數的名稱）。
  final bool noSpaces;

  /// 鍵盤預設大寫（環境變數的名稱）。
  final bool capitals;

  @override
  State<ProfileInput> createState() => _ProfileInputState();
}

class _ProfileInputState extends State<ProfileInput> {
  late final _controller = SecretController(text: widget.value)..masked = widget.secret && !widget.area;
  final _focus = FocusNode();
  var _shown = false;
  var _focused = false;

  @override
  void initState() {
    super.initState();
    _focus.addListener(_changed);
  }

  void _changed() {
    final left = _focused && !_focus.hasFocus;
    _focused = _focus.hasFocus;
    setState(() {});
    // 在設定頁裡：離開輸入框時存（打字時不存）。
    if (left && mounted) _ProfileCommit.of(context)?.call();
  }

  @override
  void didUpdateWidget(ProfileInput old) {
    super.didUpdateWidget(old);
    if (widget.value != _controller.text) _controller.text = widget.value;
    _controller.masked = widget.secret && !widget.area && !_shown;
  }

  @override
  void dispose() {
    _focus.removeListener(_changed);
    _focus.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final focused = _focus.hasFocus;
    TextStyle style(Color color) => widget.area
        ? TapText.mono(11.6071, height: 18.5714, color: color)
        : widget.mono
        // 等寬字在網頁端大一號（`.mono` 的輸入框量到每個字 7 寬）。
        ? TapText.mono(14, height: 19.5, color: color)
        : TapText.sans(13, height: 19.5, color: color);
    return Semantics(
      label: widget.label,
      textField: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _focus.requestFocus,
        child: TapFieldFrame(
          focused: focused,
          // 單行的與下拉選單同高（電腦 34、觸控 40）。
          constraints: widget.area
              ? BoxConstraints(minHeight: 72 * k)
              : BoxConstraints.tightFor(height: tapSelectHeight(context)),
          padding: EdgeInsets.symmetric(horizontal: 11 * k, vertical: widget.area ? 8 * k : 0),
          alignment: widget.area ? Alignment.topLeft : Alignment.centerLeft,
          child: () {
            final secret = widget.secret && !widget.area;
            final field = CupertinoTextField(
              cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
              controller: _controller,
              focusNode: _focus,
              autofocus: widget.autofocus,
              decoration: null,
              padding: EdgeInsets.zero,
              style: style(c.fg),
              placeholder: widget.placeholder,
              placeholderStyle: style(c.mutedFg),
              cursorColor: c.brand,
              autocorrect: false,
              enableSuggestions: secret ? false : platformEnableSuggestions(asciiOnly: widget.capitals),
              minLines: widget.area ? widget.rows : 1,
              maxLines: widget.area ? null : 1,
              keyboardType: widget.area ? TextInputType.multiline : TextInputType.text,
              textCapitalization: widget.capitals ? TextCapitalization.characters : TextCapitalization.none,
              inputFormatters: [
                if (widget.maxLength != null) LengthLimitingTextInputFormatter(widget.maxLength),
                if (widget.noSpaces) FilteringTextInputFormatter.deny(RegExp(r'\s')),
              ],
              onChanged: widget.onChanged,
              // 單行的按回車也存（多行的回車是換行）。
              onSubmitted: widget.area ? null : (_) => _ProfileCommit.of(context)?.call(),
            );
            if (!secret) return field;
            return Row(
              spacing: 6 * k,
              children: [
                Expanded(child: field),
                SecretEye(
                  shown: _shown,
                  onToggle: () => setState(() {
                    _shown = !_shown;
                    _controller.masked = !_shown;
                  }),
                ),
              ],
            );
          }(),
        ),
      ),
    );
  }
}

/// 下拉選擇：共用的 [TapSelect]（左右排時照最長的選項，180 到 260 寬；上下排時撐滿）。
class ProfileSelect extends StatelessWidget {
  const ProfileSelect({
    super.key,
    required this.label,
    required this.value,
    required this.options,
    required this.onChanged,
  });

  /// 無障礙名稱。
  final String label;
  final String value;
  final List<(String, String)> options;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) =>
      TapSelect<String>(label: label, value: value, options: options, fill: _stacked(context), onChanged: onChanged);
}

/// 連線欄位：直接填值，背後是那個環境變數；密鑰可以換成另外幾種變數名稱。
class _ConnectionInput extends StatelessWidget {
  const _ConnectionInput({
    super.key,
    required this.field,
    required this.placeholder,
    required this.shadowed,
    required this.env,
    required this.onEnv,
    required this.onType,
  });

  final ConnectionField field;

  /// 沒填時寫什麼（CLI 自己的設定裡現在的值）。
  final String placeholder;

  /// 會被 CLI 自己的設定蓋過的變數名稱。
  final Set<String> shadowed;
  final List<EnvRowData> env;

  /// 換了變數名稱（馬上存）。
  final ValueChanged<List<EnvRowData>> onEnv;

  /// 打字改的值（離開輸入框時才存）。
  final ValueChanged<List<EnvRowData>> onType;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final names = [for (final item in field.names) item.name];
    final current = env.where((item) => names.contains(item.name.trim())).firstOrNull;
    final name = current?.name.trim() ?? names.first;
    void write(String value, [String? nextName]) {
      final next = nextName ?? name;
      final changed = nextName == null ? onType : onEnv;
      if (current != null) {
        if (value.trim().isEmpty && next == name) {
          changed([
            for (final item in env)
              if (item.id != current.id) item,
          ]);
        } else {
          current
            ..name = next
            ..value = value;
          changed([...env]);
        }
      } else if (value.trim().isNotEmpty) {
        changed([...env, EnvRowData(next, value)]);
      }
    }

    return ProfileField(
      label: field.label,
      hint: field.note,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 4 * k,
        children: [
          if (field.names.length > 1)
            ProfileSelect(
              label: '${field.label}用哪个环境变量',
              value: name,
              options: [for (final item in field.names) (item.name, item.label)],
              onChanged: (next) => write(current?.value ?? '', next),
            ),
          ProfileInput(
            label: field.label,
            value: current?.value ?? '',
            placeholder: placeholder,
            secret: field.id == 'key' || secretName(name),
            onChanged: write,
          ),
          if (field.names.length == 1) _VarName(name),
          if (current != null && shadowed.contains(name)) _ShadowNote(name),
        ],
      ),
    );
  }
}

/// Codex 用哪個供應者：沿用 config.toml 選的，或換成那裡定義的另一個、OpenAI（官方）。
class _ProviderSelect extends StatelessWidget {
  const _ProviderSelect({required this.config, required this.value, required this.onChanged});

  final Json config;
  final String? value;
  final ValueChanged<String?> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final providers = [
      if (config['providers'] is List)
        for (final item in config['providers'] as List)
          if (item is Map && item['id'] is String) item,
    ];
    String label(Map item) => [
      if (item['name'] is String && (item['name'] as String).isNotEmpty)
        item['name'] as String
      else
        item['id'] as String,
      if (item['host'] is String && (item['host'] as String).isNotEmpty) item['host'] as String,
    ].join(' · ');
    final active = providers.where((item) => item['active'] == true).firstOrNull;
    final known = value == null || value == 'openai' || providers.any((item) => item['id'] == value);
    final hint = TapText.sans(11.1429, height: 16.7143, color: c.mutedFg);
    final select = ProfileSelect(
      label: '供应者',
      value: value ?? '',
      options: [
        ('', '当前：${active != null ? label(active) : (currentValue(config, 'provider') ?? 'OpenAI（官方）')}'),
        for (final item in providers) (item['id'] as String, label(item)),
        ('openai', 'OpenAI（官方）'),
        if (!known) (value!, value!),
      ],
      onChanged: (next) => onChanged(next.isEmpty ? null : next),
    );
    final note = Text.rich(
      TextSpan(
        children: [
          const TextSpan(text: '选了别的会在启动参数里加上 '),
          TextSpan(
            text: '-c model_provider=…',
            style: TapText.mono(10.2514, height: 16.7143, color: c.mutedFg).copyWith(backgroundColor: c.muted),
          ),
        ],
      ),
      style: hint,
    );
    final stacked = _stacked(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 4 * k,
      children: [
        ProfileField(label: '供应者', child: select),
        Padding(
          padding: EdgeInsets.only(left: stacked ? 0 : 103 * k),
          child: note,
        ),
      ],
    );
  }
}

/// Claude Code 的一個開關：沿用它自己的設定、開（1）或關（0）。
class _SwitchField extends StatelessWidget {
  const _SwitchField({
    super.key,
    required this.item,
    required this.env,
    required this.inherited,
    required this.shadowed,
    required this.onEnv,
  });

  final AgentSwitch item;
  final List<EnvRowData> env;

  /// settings.json 裡寫的值。
  final String? inherited;
  final bool shadowed;
  final ValueChanged<List<EnvRowData>> onEnv;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final current = env.where((entry) => entry.name.trim() == item.name).firstOrNull;
    final value = current == null ? '' : (switchOn(current.value) ? 'on' : 'off');
    final inheritedOn = inherited != null && switchOn(inherited!);
    return ProfileField(
      label: item.label,
      hint: item.hint,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 4 * k,
        children: [
          SettingsSeg<String>(
            label: item.label,
            value: value,
            stretch: true,
            options: [('', inherited == null ? '沿用' : '沿用（${inheritedOn ? '开' : '关'}）'), ('on', '开'), ('off', '关')],
            onChanged: (next) {
              final rest = [
                for (final entry in env)
                  if (!identical(entry, current)) entry,
              ];
              onEnv(next.isEmpty ? rest : [...rest, EnvRowData(item.name, next == 'on' ? '1' : '0')]);
            },
          ),
          _VarName(item.name),
          if (current != null && shadowed) _ShadowNote(item.name),
        ],
      ),
    );
  }
}

/// 其他環境變數的一列（`.env-row`）：名稱｜值｜移除；窄的時候名稱與值上下排，移除在名稱的右邊。
class EnvRow extends StatelessWidget {
  const EnvRow({
    super.key,
    required this.row,
    required this.shadowed,
    required this.onName,
    required this.onValue,
    required this.onRemove,
  });

  final EnvRowData row;
  final bool shadowed;
  final ValueChanged<String> onName;
  final ValueChanged<String> onValue;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final name = ProfileInput(
      label: '环境变量的名称',
      value: row.name,
      placeholder: '名称',
      noSpaces: true,
      capitals: true,
      onChanged: onName,
    );
    final value = ProfileInput(
      label: '${row.name.isEmpty ? '环境变量' : row.name} 的值',
      value: row.value,
      placeholder: '值',
      secret: secretName(row.name.trim()),
      onChanged: onValue,
    );
    final remove = IconSquare(
      icon: TapIcon.x,
      label: '移除 ${row.name.isEmpty ? '这一行' : row.name}',
      size: 26 * k,
      glyph: 15,
      onTap: onRemove,
    );
    final Widget fields;
    if (_stacked(context)) {
      fields = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          Row(
            spacing: 6 * k,
            children: [
              Expanded(child: name),
              remove,
            ],
          ),
          Padding(
            padding: EdgeInsets.only(right: 32 * k),
            child: value,
          ),
        ],
      );
    } else {
      fields = Row(
        spacing: 6 * k,
        children: [
          Expanded(flex: 2, child: name),
          Expanded(flex: 3, child: value),
          remove,
        ],
      );
    }
    if (!shadowed) return fields;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 6 * k,
      children: [fields, _ShadowNote(row.name.trim())],
    );
  }
}

/// 加一列環境變數，或批量粘貼（一行一個「名稱=值」，同名的換掉）。
class EnvAdd extends StatefulWidget {
  const EnvAdd({super.key, required this.env, required this.onEnv});

  final List<EnvRowData> env;
  final ValueChanged<List<EnvRowData>> onEnv;

  @override
  State<EnvAdd> createState() => _EnvAddState();
}

class _EnvAddState extends State<EnvAdd> {
  var _pasting = false;
  var _text = '';
  var _problem = '';

  void _add() {
    final parsed = parseEnv(_text);
    if (parsed.error != null) {
      setState(() => _problem = parsed.error!);
      return;
    }
    final names = {for (final item in parsed.env) item.name};
    widget.onEnv([
      for (final item in widget.env)
        if (!names.contains(item.name.trim())) item,
      for (final item in parsed.env) EnvRowData(item.name, item.value),
    ]);
    setState(() {
      _text = '';
      _problem = '';
      _pasting = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    if (_pasting) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          ProfileInput(
            label: '批量粘贴环境变量',
            value: _text,
            area: true,
            rows: 4,
            autofocus: true,
            placeholder: 'ANTHROPIC_BASE_URL=https://…\nANTHROPIC_AUTH_TOKEN=…',
            onChanged: (value) => _text = value,
          ),
          if (_problem.isNotEmpty) FormError(_problem),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            spacing: 8 * k,
            children: [
              TapButton(label: '取消', small: true, onPressed: () => setState(() => _pasting = false)),
              TapButton(label: '全部添加', small: true, onPressed: _add),
            ],
          ),
        ],
      );
    }
    return Wrap(
      spacing: 12 * k,
      runSpacing: 4 * k,
      children: [
        TapTextButton(
          label: '添加',
          icon: TapIcon.plus,
          iconSize: 14,
          size: 11.6071,
          height: hitOf(context),
          onPressed: () => widget.onEnv([...widget.env, EnvRowData()]),
        ),
        TapTextButton(
          label: '批量粘贴',
          icon: TapIcon.clipboardPaste,
          iconSize: 14,
          size: 11.6071,
          height: hitOf(context),
          onPressed: () => setState(() => _pasting = true),
        ),
      ],
    );
  }
}

/// 表單最後的一列（`.profile-manage-row`）：圖示、名稱，右邊可以有一句說明；按著時底色 --muted。
class _ManageRow extends StatefulWidget {
  const _ManageRow({required this.label, required this.icon, required this.color, required this.onTap, this.note});

  final String label;
  final TapIcon icon;
  final Color color;
  final VoidCallback? onTap;
  final String? note;

  @override
  State<_ManageRow> createState() => _ManageRowState();
}

class _ManageRowState extends State<_ManageRow> {
  var _hot = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final enabled = widget.onTap != null;
    return FocusTap(
      onTap: widget.onTap,
      unit: k,
      ring: RingStyle.inside,
      onPress: (down) => setState(() => _hot = down),
      child: Semantics(
        container: true,
        button: true,
        enabled: enabled,
        label: widget.label,
        hint: widget.note,
        onTap: widget.onTap,
        excludeSemantics: true,
        child: MouseRegion(
          cursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
          onEnter: (_) => setState(() => _hot = true),
          onExit: (_) => setState(() => _hot = false),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: enabled ? (_) => setState(() => _hot = true) : null,
            onTapCancel: () => setState(() => _hot = false),
            onTapUp: (_) => setState(() => _hot = false),
            onTap: widget.onTap,
            child: Container(
              constraints: BoxConstraints(minHeight: 46 * k),
              padding: EdgeInsets.symmetric(vertical: 8 * k, horizontal: 14 * k),
              color: enabled && _hot ? c.muted : null,
              child: Row(
                spacing: 8 * k,
                children: [
                  TapIconView(widget.icon, size: 15 * k, color: widget.color),
                  Text(widget.label, style: TapText.sans(12.5357, height: 18.8036, color: widget.color)),
                  // 說明靠右，放不下時換行（綁了帳號的說明較長，手機上一行放不下）。
                  Expanded(
                    child: widget.note == null
                        ? const SizedBox.shrink()
                        : Text(
                            widget.note!,
                            textAlign: TextAlign.right,
                            style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg),
                          ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 小的實心紅確認鍵（`.button.is-small.is-danger` 加 ArmedButton）：出現後 0.6 秒內按了不算（連點兩下不會直接刪）。
class _ArmedDanger extends StatefulWidget {
  const _ArmedDanger({required this.label, required this.onPressed, this.busy = false});

  final String label;
  final VoidCallback? onPressed;
  final bool busy;

  @override
  State<_ArmedDanger> createState() => _ArmedDangerState();
}

class _ArmedDangerState extends State<_ArmedDanger> {
  var _armed = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer(const Duration(milliseconds: 600), () {
      if (mounted) setState(() => _armed = true);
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
    final enabled = widget.onPressed != null;
    final run = enabled && _armed ? widget.onPressed : null;
    const white = Color(0xffffffff);
    return FocusTap(
      onTap: run,
      radius: TapSizes.radiusSm * 7 / 8,
      child: Semantics(
        container: true,
        button: true,
        enabled: enabled,
        label: widget.label,
        onTap: run,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: run,
          child: Opacity(
            opacity: enabled ? (_armed ? 1 : 0.7) : 0.5,
            // 主題的掛勾樣式（`.button.is-small.is-danger`）。
            child: PartButton(
              variants: const {'danger-fill', 'small'},
              disabled: run == null,
              box: BoxDecoration(
                color: c.destructiveFill,
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * 7 / 8),
              ),
              foreground: white,
              builder: (context, decoration, part, ink) => Container(
                height: UiScale.touchOf(context) ? 34 : 28 * desktopPx,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: decoration,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 7,
                  children: [
                    if (widget.busy) Spinner(size: 14, color: ink),
                    Text(
                      PartText.text(part, TapType.buttonCase.apply(widget.label)),
                      style: PartText.style(
                        part,
                        TapText.sans(
                          11.6071,
                          height: 17.4107,
                          weight: TapType.button,
                          letterSpacing: noSpacing,
                          color: white,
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

/// 測試結果的一行（`.profile-test`）：前面 13 的圖示，字是 12×縮放、行高 1.45，可以換行。
class _TestRow extends StatelessWidget {
  const _TestRow({required this.text, required this.color, this.icon, this.live = false});

  final String text;
  final Color color;

  /// 沒有是轉圈。
  final TapIcon? icon;
  final bool live;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return Semantics(
      liveRegion: live,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 5 * k,
        children: [
          Padding(
            padding: EdgeInsets.only(top: 2 * k),
            child: icon == null
                ? Spinner(size: 13 * k, color: color)
                : TapIconView(icon!, size: 13 * k, stroke: 2, color: color),
          ),
          Expanded(
            child: Text(text, style: TapText.sans(11.1429, height: 16.1571, color: color)),
          ),
        ],
      ),
    );
  }
}

/// 正在測試（`.profile-test.is-running`）。
class TestRunning extends StatelessWidget {
  const TestRunning(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) => _TestRow(text: text, color: TapTheme.colorsOf(context).mutedFg);
}

/// 測試的請求失敗（`.profile-test.is-failed`）。
class TestFailed extends StatelessWidget {
  const TestFailed(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) =>
      _TestRow(text: text, color: TapTheme.colorsOf(context).destructive, icon: TapIcon.circleX, live: true);
}

/// 測試的結果（ProfileSheet.tsx 的 TestLine）：能用（多久、連到哪裡）或錯在哪裡，要注意的一行，可用模型一行。
class TestLine extends StatelessWidget {
  const TestLine({super.key, required this.result});

  final ProfileTest result;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final models = modelsLine(result.models);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 3 * k,
      children: [
        _TestRow(
          text: testSummary(result),
          color: result.ok ? c.success : c.destructive,
          icon: result.ok ? TapIcon.circleCheck : TapIcon.circleX,
          live: true,
        ),
        if (result.warning case final warning? when warning.isNotEmpty)
          _TestRow(text: warning, color: c.warning, icon: TapIcon.circleAlert),
        if (models != null)
          Padding(
            padding: EdgeInsets.only(left: 18 * k),
            child: Text(models, style: TapText.sans(11.1429, height: 16.1571, color: c.mutedFg)),
          ),
      ],
    );
  }
}
