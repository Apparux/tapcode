// 設定服務器區的「连接方式」：
// - tailnet 私有访问：照 `GET /system/connection-guidance` 的 tailnet 診斷顯示七種狀態；`private` 寫網址，`serveExample`
//   只顯示、可複製，Tap-Code 不執行、不改 Serve／Funnel。「检查访问方式」重新讀取。
// - 附近连接：「允许在局域网发现」、局域网接口、实例名称，改了就以帶 `expectedRevision` 的 PATCH 保存；設定已保存不等於已
//   生效，生效與否照 `effective`／`reason` 另寫。埠被占用時提供「重新选择端口」（`reselectPort:true`）。
// - 「显示服务器指纹」：生效時把 `spkiSha256` 排成 8 組大寫十六進位（跟附近核對頁同一個元件），可朗讀、複製完整指紋。
// 只在根伺服器經原網址提供管理接口時出現（`capabilities.connectionGuidance`，見 SettingsController.connectionGuidance）。
import 'dart:async';

import 'package:flutter/semantics.dart' show SemanticsProperties;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../api/api.dart' show Api, ApiError;
import '../../logic/connection_guidance.dart';
import '../../logic/nearby_fingerprint.dart' show formatFingerprintForCopy;
import '../../platform/speech.dart';
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../ui/agent_pages.dart';
import '../../ui/controls.dart';
import '../../ui/fingerprint_groups.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/metric_cards.dart' show MetricPill, MetricTone;
import 'parts.dart';
import 'settings.dart';

const _idleText = '更改自动保存至此服务器';

class ConnectionPage extends StatefulWidget {
  const ConnectionPage({super.key});

  @override
  State<ConnectionPage> createState() => _ConnectionPageState();
}

class _ConnectionPageState extends State<ConnectionPage> {
  static const _path = '/system/connection-guidance';

  /// 這一頁的請求最多等多久：GET 與 PATCH 的回應都要等後端做完 tailnet 探測（最多三條命令、各 3 秒），Api 預設的 10 秒
  /// 不夠，逾時會誤報成連不上執行內核。
  static const _wait = Duration(seconds: 20);

  late final SettingsController _controller = SettingsScope.read(context);
  Api get _api => _controller.localApi;

  ConnectionGuidance? _data;
  String? _readError;
  var _checking = false;

  /// 請求編號：最後送出的，與已採用的回應是哪一次送出的。較早送出的回應晚到時不採用（見 [_accept]）。
  var _issued = 0;
  var _applied = 0;

  var _save = SaveState.idle;
  var _saveText = _idleText;
  var _busy = false;

  /// 修改時 revision 已變：先刷新才能再改。[_staleAt] 是那次送出的 revision。
  var _stale = false;
  int? _staleAt;

  /// 上一次因埠被占用而失敗的修改：「重新选择端口」照它加上 `reselectPort:true` 重送。
  ({bool enabled, String? interfaceId, String? instanceName})? _portRetry;

  final _name = TextEditingController();
  String? _nameError;
  var _nameFocused = false;

  /// 保存期間又送出了名稱：目前的保存結束後接著保存，不丟掉。
  var _namePending = false;
  String? _inFlightName;

  /// 附近連接正在發布（`announcing`）時每 2 秒重讀一次，最多 [_announceLimit] 次（30 秒）；不再是發布中就停。
  Timer? _announcePoll;
  var _announcePolls = 0;
  static const _announceLimit = 15;

  /// 正在「重新检查」。
  var _rechecking = false;

  var _showFingerprint = false;
  var _copied = false;
  Timer? _copiedTimer;
  var _speaking = false;
  String? _speechNote;
  StreamSubscription<void>? _speechDone;

  @override
  void initState() {
    super.initState();
    // 念完（或被停下）時按鈕回到「朗读指纹」。
    _speechDone = Speech.done.listen((_) {
      if (mounted) setState(() => _speaking = false);
    });
    unawaited(_load());
  }

  @override
  void dispose() {
    _flushOnLeave();
    _announcePoll?.cancel();
    _copiedTimer?.cancel();
    unawaited(_speechDone?.cancel());
    if (_speaking) unawaited(Speech.stop());
    _name.dispose();
    super.dispose();
  }

  /// 離頁時若實例名稱尚有已輸入且合法的未保存修改，靜默補送一次 PATCH 以防丟稿。
  void _flushOnLeave() {
    final data = _data;
    if (data == null || _stale || _busy) return;
    final name = _name.text.trim();
    if (name == (data.nearby.instanceName ?? '') || name == _inFlightName) return;
    if (validateInstanceName(name) != null) return;
    _inFlightName = name;
    unawaited(
      _api
          .patchWithin<Map<String, dynamic>>(
            _path,
            nearbyPatch(
              revision: data.revision,
              enabled: data.nearby.enabled,
              interfaceId: data.nearby.interfaceId,
              instanceName: name,
            ),
            _wait,
          )
          .catchError((Object _) => <String, dynamic>{}),
    );
  }

  Future<ConnectionGuidance> _read() async =>
      ConnectionGuidance.fromJson(await _api.get<Map<String, dynamic>>(_path, wait: _wait));

  /// 採用第 [id] 次請求的回應：revision 比畫面上的新就採用，不看編號（後送出的 GET 可能先拿到後端的設定鎖、讀到舊的
  /// revision 又先回來，較早送出的保存帶著新的 revision 晚到時仍要採用）；revision 相同時才用編號挑較晚送出的；比畫面上的
  /// 舊就不採用。不然畫面回到舊的設定，下一次修改帶著舊的 revision 一定撞 revision_changed。[force] 是「刷新」：一律採用
  /// （後端的資料目錄重設等原因讓 revision 變小時，才能換上）。
  bool _accept(int id, ConnectionGuidance data, {bool force = false}) {
    final current = _data;
    if (!force && current != null) {
      if (data.revision < current.revision || data.revision == current.revision && id < _applied) {
        // 不採用時照畫面上的資料繼續跟著發布：送出更改或重新檢查前已取消排定的重讀、重讀的這一次也用掉了，不重新排的話
        // 停在「正在发布」不再更新。
        _followAnnouncing(current.nearby);
        return false;
      }
    }
    if (id > _applied) _applied = id;
    _apply(data);
    return true;
  }

  /// 讀取：[check] 是「检查访问方式」，[refresh] 是 revision 已變後的「刷新」（結果寫在附近連接的狀態列）。
  Future<void> _load({bool check = false, bool refresh = false}) async {
    final id = ++_issued;
    if (check) setState(() => _checking = true);
    try {
      final data = await _read();
      if (!mounted) return;
      setState(() {
        final accepted = _accept(id, data, force: refresh);
        _readError = null;
        // 「刷新」成功，或讀到比遇到 revision_changed 時新的設定，狀態列才不再要求刷新（較早送出的檢查晚到時不算）。
        final behind = _staleAt;
        if (refresh || (_stale && accepted && behind != null && data.revision > behind)) {
          _stale = false;
          _staleAt = null;
          _save = SaveState.idle;
          _saveText = _idleText;
        }
      });
      _flushName();
    } catch (error) {
      if (!mounted) return;
      setState(() {
        if (refresh) {
          _save = SaveState.error;
          _saveText = '读取失败：${guidanceErrorMessage(error)}';
        } else {
          _readError = guidanceErrorMessage(error);
        }
      });
    } finally {
      if (mounted && check) setState(() => _checking = false);
    }
  }

  void _apply(ConnectionGuidance data) {
    // 輸入框裡有使用者改過、還沒保存的名稱時不蓋掉（保存期間送出的會接著保存，見 [_namePending]）。
    final edited = _name.text.trim() != (_data?.nearby.instanceName ?? '');
    _data = data;
    if (!_nameFocused && !edited) {
      _name.text = data.nearby.instanceName ?? '';
      _nameError = null;
    }
    // 指紋換了或不再生效：收起，不留舊的指紋在畫面上。
    if (data.nearby.fingerprint == null) _showFingerprint = false;
    _followAnnouncing(data.nearby);
  }

  /// 正在發布時排下一次重讀（2 秒後）；不再是發布中、或已經重讀滿 30 秒就停。
  void _followAnnouncing(NearbyGuidance nearby) {
    if (!nearby.announcing) {
      _announcePoll?.cancel();
      _announcePoll = null;
      _announcePolls = 0;
      return;
    }
    if (_announcePoll?.isActive ?? false) return;
    if (_announcePolls >= _announceLimit) return;
    _announcePolls++;
    _announcePoll = Timer(const Duration(seconds: 2), () {
      if (mounted) unawaited(_load());
    });
  }

  /// 使用者剛送出更改或重新檢查：之前的輪詢可能已經用滿 30 秒，這一次的發布要重新跟到結束。
  void _restartAnnounceFollow() {
    _announcePoll?.cancel();
    _announcePoll = null;
    _announcePolls = 0;
  }

  /// 「重新检查」：執行內核清掉暫停、立刻重試一次，回應照 GET 寫最新的狀態。
  Future<void> _recheck() async {
    if (_rechecking || _busy) return;
    final id = ++_issued;
    setState(() => _rechecking = true);
    try {
      final json = await _api.post<Map<String, dynamic>>('$_path/recheck', const {}, _wait);
      if (!mounted) return;
      setState(() {
        _restartAnnounceFollow();
        _accept(id, ConnectionGuidance.fromJson(json));
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _save = SaveState.error;
        _saveText = '重新检查失败：${guidanceErrorMessage(error)}';
      });
    } finally {
      if (mounted) setState(() => _rechecking = false);
    }
  }

  Future<void> _patch({
    required bool enabled,
    String? interfaceId,
    String? instanceName,
    bool reselectPort = false,
  }) async {
    final data = _data;
    if (data == null || _busy) return;
    final id = ++_issued;
    setState(() {
      _busy = true;
      _save = SaveState.saving;
      _saveText = '正在保存…';
      _stale = false;
      _staleAt = null;
    });
    try {
      final json = await _api.patchWithin<Map<String, dynamic>>(
        _path,
        nearbyPatch(
          revision: data.revision,
          enabled: enabled,
          interfaceId: interfaceId,
          instanceName: instanceName,
          reselectPort: reselectPort,
        ),
        _wait,
      );
      if (instanceName != null && _inFlightName == instanceName) _inFlightName = null;
      if (!mounted) return;
      setState(() {
        _restartAnnounceFollow();
        _accept(id, ConnectionGuidance.fromJson(json));
        _saved();
      });
    } catch (error) {
      if (!mounted) return;
      // 逾時或連線中斷（狀態 0），或反向代理的 502、503、504（沒有代碼；後端自己的錯誤都帶代碼）：後端可能已經提交，只是
      // 回應沒有回來。先重新讀取，確認了就算已保存。
      final unconfirmed =
          error is ApiError &&
          error.code == null &&
          (error.status == 0 || const {502, 503, 504}.contains(error.status));
      if (unconfirmed &&
          await _confirm(
            revision: data.revision,
            enabled: enabled,
            interfaceId: interfaceId,
            instanceName: instanceName,
          )) {
        return;
      }
      if (!mounted) return;
      setState(() {
        _stale = isRevisionChanged(error);
        _staleAt = _stale ? data.revision : null;
        _portRetry = isPortInUse(error)
            ? (enabled: enabled, interfaceId: interfaceId, instanceName: instanceName)
            : null;
        _save = SaveState.error;
        _saveText = '保存失败：${guidanceErrorMessage(error)}';
      });
    } finally {
      if (mounted) {
        if (instanceName != null && _inFlightName == instanceName) _inFlightName = null;
        setState(() => _busy = false);
        _flushName();
      } else {
        if (instanceName != null && _inFlightName == instanceName) _inFlightName = null;
      }
    }
  }

  /// 送出排隊的名稱：保存已結束才送；設定已變（revision_changed）時留到刷新之後，不帶著舊的 revision 再撞一次。
  void _flushName() {
    if (!_namePending || _busy || _stale) return;
    _namePending = false;
    _saveName();
  }

  void _saved() {
    _portRetry = null;
    _save = SaveState.ok;
    _saveText = '已保存';
  }

  /// 保存的回應沒有回來時重新讀取：revision 已前進、記住的意圖跟送出的一致，就當成已保存。讀到了但不一致時照樣換上
  /// 最新的設定（下一次修改帶最新的 revision）。
  Future<bool> _confirm({
    required int revision,
    required bool enabled,
    String? interfaceId,
    String? instanceName,
  }) async {
    final id = ++_issued;
    try {
      final after = await _read();
      if (!mounted) return true;
      final landed = patchLanded(
        after,
        revision: revision,
        enabled: enabled,
        interfaceId: interfaceId,
        instanceName: instanceName,
      );
      setState(() {
        if (landed) _restartAnnounceFollow();
        _accept(id, after);
        if (landed) _saved();
      });
      return landed;
    } catch (_) {
      return false;
    }
  }

  void _fail(String reason) => setState(() {
    _save = SaveState.error;
    _saveText = '保存失败：$reason';
    _portRetry = null;
  });

  void _toggle(bool on) {
    final data = _data!;
    if (!on) {
      unawaited(_patch(enabled: false, interfaceId: data.nearby.interfaceId));
      return;
    }
    final interface = data.interfaceForEnable;
    // 有幾張網卡又沒選過時不猜：先請使用者選（後端也會回 invalid_interface）。
    if (interface == null) return _fail('请选择可用的局域网接口');
    unawaited(_patch(enabled: true, interfaceId: interface));
  }

  void _pickInterface(String id) {
    final data = _data!;
    if (data.nearby.interfaceId == id) return;
    unawaited(_patch(enabled: data.nearby.enabled, interfaceId: id));
  }

  void _saveName() {
    final data = _data;
    if (data == null) return;
    final name = _name.text.trim();
    if (name == (data.nearby.instanceName ?? '')) {
      setState(() => _nameError = null);
      return;
    }
    final invalid = validateInstanceName(name);
    setState(() => _nameError = invalid);
    if (invalid != null) return;
    // 另一項修改正在保存：等它結束再保存名稱（那時再比一次伺服器記住的值）。
    if (_busy) {
      _namePending = true;
      return;
    }
    _inFlightName = name;
    unawaited(_patch(enabled: data.nearby.enabled, interfaceId: data.nearby.interfaceId, instanceName: name));
  }

  void _reselectPort() {
    final retry = _portRetry;
    if (retry == null) return;
    unawaited(
      _patch(
        enabled: retry.enabled,
        interfaceId: retry.interfaceId,
        instanceName: retry.instanceName,
        reselectPort: true,
      ),
    );
  }

  Future<void> _copy(String text) async {
    try {
      await Clipboard.setData(ClipboardData(text: text));
    } catch (_) {
      // 沒有剪貼簿的環境：不影響其他操作。
    }
  }

  Future<void> _copyFingerprint(List<String> groups) async {
    await _copy(formatFingerprintForCopy(groups));
    if (!mounted) return;
    _copiedTimer?.cancel();
    setState(() => _copied = true);
    _copiedTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  Future<void> _speak(List<String> groups) async {
    if (_speaking) {
      setState(() => _speaking = false);
      await Speech.stop();
      return;
    }
    final ok = await Speech.speak(fingerprintSpeech(groups));
    if (!mounted) return;
    setState(() {
      _speaking = ok;
      _speechNote = ok ? null : '当前设备无法朗读，请逐组读出指纹。';
    });
  }

  @override
  Widget build(BuildContext context) {
    SettingsScope.of(context);
    final data = _data;
    if (data == null) {
      final error = _readError;
      if (error == null) return const SettingsLoading();
      final c = TapTheme.colorsOf(context);
      return SettingsSections(
        children: [
          SettingsSection(
            title: '连接方式',
            children: [
              SettingRow(
                title: '读取连接方式失败',
                note: error,
                noteColor: c.destructive,
                trailing: TapButton(label: '重试', small: true, onPressed: _load),
              ),
            ],
          ),
        ],
      );
    }
    return SettingsSections(
      children: [
        SettingAnchor(ids: const {'connection-tailnet'}, child: _tailnet(context, data.tailnet)),
        SettingAnchor(ids: const {'connection-nearby'}, child: _nearby(context, data)),
        _interfaces(context, data),
      ],
    );
  }

  Widget _tailnet(BuildContext context, TailnetGuidance tailnet) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return SettingsSection(
      title: 'tailnet 私有访问',
      icon: TapIcon.globe,
      note: '由服务器上的 tailscale serve 在 tailnet 内提供 HTTPS 访问。Tap-Code 仅检查本机设置，不会执行或更改 Serve、Funnel 与 tailnet 策略。',
      children: [
        SettingRow(
          title: '访问状态',
          note: tailnet.detail,
          trailing: MetricPill(text: tailnet.state.title, tone: _tone(tailnetTone(tailnet.state)), compact: true),
        ),
        if (tailnet.privateUrl case final url?) ...[
          _CopyRow(label: '私有网址', value: url, note: '仅核对本机设置，不代表其他设备的访问权限、DNS 与网络均已就绪。', onCopy: () => _copy(url)),
        ],
        if (tailnet.serveExample case final example?) ...[
          _CopyRow(label: '手动配置示例', value: example, note: '请在服务器上手动执行。Tap-Code 不会执行此命令。', onCopy: () => _copy(example)),
        ],
        if (tailnet.cliVersion case final version?) FactRow(label: 'Tailscale 版本', value: version, mono: true),
        Padding(
          padding: EdgeInsets.fromLTRB(setX * k, 8 * k, setX * k, 12 * k),
          child: Row(
            children: [
              TapButton(
                label: _checking ? '正在检查…' : '检查访问方式',
                icon: TapIcon.refreshCw,
                small: true,
                busy: _checking,
                onPressed: _checking ? null : () => _load(check: true),
              ),
              if (_readError case final error?) ...[
                SizedBox(width: 10 * k),
                Expanded(
                  child: Text('检查失败：$error', style: TapText.sans(11.5, height: 16.5, color: c.destructive)),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _nearby(BuildContext context, ConnectionGuidance data) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final nearby = data.nearby;
    final status = nearbyStatus(nearby);
    final groups = nearby.fingerprint;
    return SettingsSection(
      title: '附近连接',
      icon: TapIcon.wifi,
      note: '在所选局域网接口发布此服务器，供附近的 iOS 与 macOS 客户端发现。其他设备连接前须核对服务器指纹或扫描配对码。',
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(setX * k, 10 * k, setX * k, 6 * k),
          child: Row(
            spacing: 10 * k,
            children: [
              Expanded(
                child: StatusLine(state: _save, text: _saveText, inset: false),
              ),
              if (_stale) TapButton(label: '刷新', small: true, onPressed: _busy ? null : () => _load(refresh: true)),
              if (_portRetry != null) TapButton(label: '重新选择端口', small: true, onPressed: _busy ? null : _reselectPort),
              // 執行內核停止自動重試的暫停狀態（本地網路權限被拒、名稱衝突、接口不可用）：處理好之後立刻重試一次。
              if (nearby.recheckable)
                TapButton(
                  label: _rechecking ? '正在检查…' : '重新检查',
                  small: true,
                  onPressed: _busy || _rechecking ? null : _recheck,
                ),
            ],
          ),
        ),
        SettingSwitch(title: '允许在局域网发现', value: nearby.enabled, onChanged: _busy ? null : _toggle),
        SettingRow(
          title: '状态',
          note: status.detail,
          trailing: MetricPill(
            text: status.label,
            tone: _tone(status.tone),
            dot: status.tone != GuidanceTone.neutral,
            compact: true,
          ),
        ),
        for (final warning in data.warnings) _Banner(text: warning),
        Padding(
          padding: EdgeInsets.fromLTRB(setX * k, 10 * k, setX * k, 10 * k),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 6 * k,
            children: [
              TapRegion(
                onTapOutside: (_) {
                  if (!_nameFocused) return;
                  _nameFocused = false;
                  FocusManager.instance.primaryFocus?.unfocus();
                  _saveName();
                },
                child: Focus(
                  onFocusChange: (focused) {
                    _nameFocused = focused;
                    if (!focused) _saveName();
                  },
                  child: LabeledField(
                    label: '实例名称',
                    controller: _name,
                    placeholder: 'Tap-Code-…',
                    maxLength: 40,
                    onSubmitted: (_) => _saveName(),
                  ),
                ),
              ),
              Text(
                _nameError ?? '附近设备看到的名称。请勿包含人名、项目名称或版本号。',
                style: settingsNoteStyle(c).copyWith(color: _nameError == null ? null : c.destructive),
              ),
            ],
          ),
        ),
        if (nearby.port case final port?) FactRow(label: '端口', value: '$port', mono: true),
        // 展開的指紋跟這一列放在一起：中間不畫分隔線。
        SettingAnchor(
          ids: const {'connection-fingerprint'},
          radius: 0,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SettingRow(
                title: '显示服务器指纹',
                note: groups == null ? '附近连接生效后可显示' : '供其他设备逐组核对',
                trailing: TapIconView(
                  _showFingerprint ? TapIcon.chevronUp : TapIcon.chevronDown,
                  size: 15 * k,
                  color: c.mutedFg,
                ),
                onTap: groups == null ? null : () => setState(() => _showFingerprint = !_showFingerprint),
              ),
              if (_showFingerprint && groups != null) _fingerprint(context, groups),
            ],
          ),
        ),
      ],
    );
  }

  Widget _fingerprint(BuildContext context, List<String> groups) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(setX * k, 2 * k, setX * k, 14 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10 * k,
        children: [
          Text('SHA-256 · 局域网入口证书的公钥。在新设备上逐组核对全部 8 组；仅凭前几位相同无法确认身份。', style: settingsNoteStyle(c)),
          FingerprintGroupGrid(
            tile: (i) => FingerprintGroupTile(index: i, value: groups[i]),
          ),
          Wrap(
            spacing: 14 * k,
            runSpacing: 6 * k,
            children: [
              TapTextButton(label: _speaking ? '停止朗读' : '朗读指纹', icon: TapIcon.volume2, onPressed: () => _speak(groups)),
              TapTextButton(
                label: _copied ? '已复制完整指纹' : '复制完整指纹',
                icon: _copied ? TapIcon.check : TapIcon.copy,
                onPressed: () => _copyFingerprint(groups),
              ),
            ],
          ),
          if (_speechNote case final note?) Text(note, style: settingsNoteStyle(c).copyWith(color: c.warning)),
        ],
      ),
    );
  }

  Widget _interfaces(BuildContext context, ConnectionGuidance data) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final selected = data.nearby.interfaceId;
    return SettingsSection(
      title: '局域网接口',
      note: '附近服务只在所选接口上发布与接受连接，不影响原有地址。',
      children: [
        if (data.interfaces.isEmpty)
          const SettingRow(title: '未找到可用的局域网接口')
        else
          for (final item in data.interfaces)
            SettingRow(
              title: item.label,
              trailing: item.id == selected
                  ? TapIconView(TapIcon.check, size: 16 * k, color: c.brand)
                  : SizedBox(width: 16 * k),
              onTap: _busy ? null : () => _pickInterface(item.id),
              semantics: SemanticsProperties(
                label: item.label,
                selected: item.id == selected,
                button: true,
                onTap: _busy ? null : () => _pickInterface(item.id),
              ),
            ),
      ],
    );
  }
}

MetricTone _tone(GuidanceTone tone) => switch (tone) {
  GuidanceTone.success => MetricTone.success,
  GuidanceTone.warning => MetricTone.warning,
  GuidanceTone.danger => MetricTone.destructive,
  GuidanceTone.neutral => MetricTone.neutral,
};

/// 等寬的值（網址、命令）加「复制」：值可能很長，放在名稱下面整行顯示，不截斷。
class _CopyRow extends StatefulWidget {
  const _CopyRow({required this.label, required this.value, required this.note, required this.onCopy});

  final String label;
  final String value;

  /// 值下面一行說明灰的小字。
  final String note;
  final Future<void> Function() onCopy;

  @override
  State<_CopyRow> createState() => _CopyRowState();
}

class _CopyRowState extends State<_CopyRow> {
  var _copied = false;
  Timer? _timer;

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _copy() async {
    await widget.onCopy();
    if (!mounted) return;
    _timer?.cancel();
    setState(() => _copied = true);
    _timer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(setX * k, 10 * k, setX * k, 8 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(widget.label, style: TapText.sans(13, height: 19.5, color: c.fg)),
              ),
              TapTextButton(
                label: _copied ? '已复制' : '复制',
                icon: _copied ? TapIcon.check : TapIcon.copy,
                onPressed: _copy,
              ),
            ],
          ),
          Container(
            padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 7 * k),
            decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
            child: Text(widget.value, style: TapText.mono(11.5, height: 17, color: c.fg)),
          ),
          Text(widget.note, style: settingsNoteStyle(c)),
        ],
      ),
    );
  }
}

/// 後端的提醒（原有地址可能已提供完整接口…）：提醒色薄染的一條。
class _Banner extends StatelessWidget {
  const _Banner({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final bg = mix(c.warning, theme.dark ? 0.14 : 0.08, c.surface, space: MixSpace.oklab);
    final fg = mix(c.warning, theme.dark ? 0.85 : 0.72, c.fg, space: MixSpace.oklab);
    return Padding(
      padding: EdgeInsets.fromLTRB(setX * k, 4 * k, setX * k, 8 * k),
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
        decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(TapSizes.radiusMd * k)),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 8 * k,
          children: [
            Padding(
              padding: EdgeInsets.only(top: 1 * k),
              child: TapIconView(TapIcon.triangleAlert, size: 14 * k, color: fg),
            ),
            Expanded(
              child: Text(text, style: TapText.sans(11.4, height: 16.5, color: fg)),
            ),
          ],
        ),
      ),
    );
  }
}
