// 設定「访问与连接 → 设备与访问令牌」（SectionId.device）：
// - 頂部操作：「扫码授权新设备」（自動辨識區域網／Tailscale 可達位址並提供膠囊切換；僅監聽 127.0.0.1 時顯示行內提醒與一鍵前往開啟局域網訪問）；
// - 第一節：「已授权的设备与中转节点」（整合當前設備「在此设备记住登录」開關與「退出登录」，標記「当前设备」與「中转节点」，未註冊獨立裝置憑據時顯示「当前设备 · 临时会话」）；
// - 第二節：「访问令牌」（過濾內部配對暫存憑據，支援新建訪問令牌與輪換重置，新令牌僅於建立或輪換後顯示一次並支援一鍵複製，不提供既有密文回讀）。
import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart' show SelectableText;

import '../../api/api.dart';
import '../../api/pairing.dart' show deviceName, registerDevice;
import '../../logic/devices.dart';
import '../../logic/format.dart' show relativeTime;
import '../../logic/local_service.dart';
import '../../logic/pair_link.dart' show isLoopbackHost;
import '../../logic/settings_nav.dart' show SectionId;
import '../../platform/local_service.dart' show LocalService, LocalServiceAction, LocalServiceStatus;
import '../../state/web_push.dart';
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/sheet.dart';
import 'appearance_page.dart' show SectionOpener;
import 'parts.dart';
import 'qr_code.dart';
import 'server_settings.dart' show CredScroll, InlineActions;
import 'settings.dart';

T? _as<T>(Object? value) => value is T ? value : null;
int? _int(Object? value) => value is num ? value.toInt() : null;

bool _detectRelayDevice(Map<String, dynamic> json, String name, String? agent) {
  if (json['relay'] == true || json['kind'] == 'relay') return true;
  final via = _as<String>(json['via']);
  if (via != null && via.trim().isNotEmpty) return true;
  if (name.contains('上的 Tap-Code') || name.contains('主机转发') || name.contains('中转节点')) return true;
  final ua = (agent ?? '').toLowerCase();
  return ua.startsWith('tap-code/') || ua.startsWith('tap-code-server');
}

/// 已授權的裝置或中轉節點（用某個訪問令牌登入後換到獨立裝置憑據）。
class DeviceInfo {
  DeviceInfo(Map<String, dynamic> json)
    : id = _as<String>(json['id']) ?? '',
      tokenId = _as<String>(json['tokenId']) ?? '',
      tokenLabel = _as<String>(json['tokenLabel']) ?? '',
      name = _as<String>(json['name']) ?? '',
      agent = _as<String>(json['agent']),
      createdAt = _int(json['createdAt']) ?? 0,
      seenAt = _int(json['seenAt']) ?? 0,
      current = json['current'] == true,
      isRelay = _detectRelayDevice(json, _as<String>(json['name']) ?? '', _as<String>(json['agent']));

  final String id;
  final String tokenId;
  final String tokenLabel;
  final String name;
  final String? agent;
  final int createdAt;
  final int seenAt;
  final bool current;
  final bool isRelay;
}

/// 訪問令牌（token）：不含密文（後端僅保存雜湊）。
class TokenInfo {
  TokenInfo(Map<String, dynamic> json)
    : id = _as<String>(json['id']) ?? '',
      label = _as<String>(json['label']) ?? '',
      createdAt = _int(json['createdAt']),
      usedAt = _int(json['usedAt']),
      agent = _as<String>(json['agent']),
      devices = _int(json['devices']) ?? 0,
      current = json['current'] == true,
      expiresAt = _int(json['expiresAt']),
      viewable = json['viewable'] == true,
      isPairing = json['pairing'] == true || json['kind'] == 'pairing';

  final String id;
  final String label;
  final int? createdAt;
  final int? usedAt;
  final String? agent;
  final int devices;
  final bool current;
  final int? expiresAt;
  final bool viewable;

  /// 內部配對背後的一次性／衍生條目：不在「访问令牌」清單展示。
  final bool isPairing;
}

String _ago(int at, int now) => agoText(relativeTime(at, now));

/// 配對與訪問令牌用途：新設備授權（设备与访问令牌），或另一台執行內核添加當前主機（共享文件夹裡的授權對象）。
enum AccessFor { device, kernel }

TapIcon _deviceIcon(DeviceInfo item) {
  if (item.isRelay) return TapIcon.server;
  return switch (describeAgent(item.agent).kind) {
    'phone' => TapIcon.smartphone,
    'tablet' => TapIcon.tablet,
    _ => TapIcon.monitor,
  };
}

/// 裝置與令牌清單，由主頁與詳情彈層共用。
class _Access extends ChangeNotifier {
  _Access(this.api) {
    reload();
  }

  final Api api;
  List<DeviceInfo>? devices;
  List<TokenInfo>? tokens;
  String? devicesError;

  Future<void> reload() async {
    try {
      final list = await api.get<List<dynamic>>('/devices');
      devices = [
        for (final item in list)
          if (item is Map) DeviceInfo(item.cast<String, dynamic>()),
      ];
      devicesError = null;
    } catch (error) {
      devicesError = '$error';
    }
    try {
      final list = await api.get<List<dynamic>>('/tokens');
      tokens = [
        for (final item in list)
          if (item is Map) TokenInfo(item.cast<String, dynamic>()),
      ];
    } catch (_) {}
    if (!_disposed) notifyListeners();
  }

  var _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// 相容舊呼叫端轉向：已整併至 [DevicePage]。
class LocalDevicePage extends StatelessWidget {
  const LocalDevicePage({super.key});

  @override
  Widget build(BuildContext context) => const DevicePage();
}

/// 设备与访问令牌：扫码授权新设备、已授权的设备与中转节点、在此设备记住登录与访问令牌。
class DevicePage extends StatefulWidget {
  const DevicePage({super.key});

  @override
  State<DevicePage> createState() => _DevicePageState();
}

class _DevicePageState extends State<DevicePage> {
  late final SettingsController _controller = SettingsScope.read(context);
  _Access? _access;
  var _rememberBusy = false;
  var _askingSignOut = false;
  var _leaving = false;

  _Access get _ensureAccess => _access ??= _Access(_controller.localApi);

  bool get _supported => _controller.localInfo?.can('devices') ?? false;
  bool get _pairing => _controller.localInfo?.can('pairing') ?? false;

  @override
  void dispose() {
    _access?.dispose();
    super.dispose();
  }

  bool _isMine(DeviceInfo device) =>
      device.current || (device.id.isNotEmpty && device.id == _controller.local.server.device);

  Future<void> _toggleRemember(bool on) async {
    if (_rememberBusy) return;
    final local = _controller.local.server;
    if (!on) {
      await _controller.servers.setRemember(local.id, false);
      return;
    }
    setState(() => _rememberBusy = true);
    try {
      if (local.device.isEmpty && _supported) {
        try {
          final phone = MediaQuery.sizeOf(context).shortestSide < 600;
          final cred = await registerDevice(_controller.localApi, deviceName(phone: phone));
          if (cred != null) {
            await _controller.servers.update(
              local.id,
              (current) => current.copyWith(token: cred.token, device: cred.device),
            );
            unawaited(_ensureAccess.reload());
          }
        } catch (_) {
          // 已為裝置憑據或伺服器不允許重複交換時，直接保留當前憑據持久化。
        }
      }
      await _controller.servers.setRemember(local.id, true);
    } finally {
      if (mounted) setState(() => _rememberBusy = false);
    }
  }

  Future<void> _confirmSignOut() async {
    if (_leaving) return;
    setState(() => _leaving = true);
    await signOut(_controller);
  }

  Future<void> _open(Widget page, String title, {ValueListenable<String>? liveTitle}) => showSheet<void>(
    context,
    title: title,
    liveTitle: liveTitle,
    builder: (_) => SettingsScope(controller: _controller, child: page),
  );

  /// 新建訪問令牌：建好之後標題更新為「访问令牌已新建」。
  Future<void> _openCreate() async {
    final access = _ensureAccess;
    final title = ValueNotifier('新建访问令牌');
    await _open(
      CreateTokenForm(title: title, onCreated: (_) => access.reload()),
      title.value,
      liveTitle: title,
    );
    title.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.of(context);
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    if (controller.localInfo == null && controller.localError != null) {
      return SettingsEmpty('读取失败：${controller.localError}', inCard: false);
    }
    if (!_supported) {
      return SettingsSections(
        children: [
          _buildCurrentDeviceFallbackCard(controller, c, k),
          const SettingsEmpty('此服务器版本不支持管理已授权设备与访问令牌。', inCard: false),
        ],
      );
    }
    final access = _ensureAccess;
    final now = DateTime.now().millisecondsSinceEpoch;
    final local = controller.local.server;
    final remembered = controller.servers.remembered(local.id);
    return ListenableBuilder(
      listenable: Listenable.merge([access, controller.servers]),
      builder: (context, _) {
        final devices = access.devices;
        final visibleTokens = [
          for (final item in access.tokens ?? const <TokenInfo>[])
            if (!item.isPairing) item,
        ];
        final hasMine = devices != null && devices.any(_isMine);
        return SettingsSections(
          children: [
            if (_pairing)
              SettingAnchor(
                ids: const {'pair'},
                child: PairDevice(onApproved: (_) => unawaited(access.reload())),
              ),
            SettingAnchor(
              ids: const {'devices'},
              child: SettingsSection(
                title: '已授权的设备与中转节点',
                note: '每台设备或中转节点各自拥有独立凭据，可单独撤销登录，不影响其他设备。',
                children: [
                  SettingAnchor(
                    ids: const {'remember'},
                    radius: 0,
                    child: SettingSwitch(
                      title: '在此设备记住登录',
                      note: '保存当前设备的登录凭据与未发送草稿；关闭后立即从本地清除',
                      value: remembered,
                      onChanged: _rememberBusy ? null : (on) => unawaited(_toggleRemember(on)),
                    ),
                  ),
                  SettingAnchor(
                    ids: const {'logout'},
                    radius: 0,
                    child: _askingSignOut
                        ? _InlineSignOutConfirm(
                            busy: _leaving,
                            onCancel: () => setState(() => _askingSignOut = false),
                            onConfirm: () => unawaited(_confirmSignOut()),
                          )
                        : SettingRow(
                            title: '退出当前设备登录',
                            note: '撤销当前设备凭据并停止接收推送，再次访问需重新验证',
                            trailing: TapButton(
                              label: '退出登录',
                              small: true,
                              quietDanger: true,
                              onPressed: _leaving ? null : () => setState(() => _askingSignOut = true),
                            ),
                          ),
                  ),
                  if (devices == null && access.devicesError == null)
                    const SettingsLoading(rows: 2, inCard: true)
                  else if (devices == null)
                    SettingsEmpty('读取失败：${access.devicesError}')
                  else ...[
                    if (!hasMine)
                      SettingsEntry(
                        icon: TapIcon.monitorSmartphone,
                        title: '当前设备 · 临时会话',
                        badge: '当前设备',
                        meta: const ['正在使用', '以访问令牌直接连接，开启记住登录可转为独立设备凭据'],
                        label: '当前设备 · 临时会话（当前设备），正在使用',
                        onTap: null,
                      ),
                    for (final item in devices)
                      () {
                        final kind = describeAgent(item.agent);
                        final mine = _isMine(item);
                        final badge = mine
                            ? '当前设备'
                            : item.isRelay
                            ? '中转节点'
                            : null;
                        return SettingsEntry(
                          icon: _deviceIcon(item),
                          title: item.name,
                          badge: badge,
                          meta: [
                            mine ? '正在使用' : '${_ago(item.seenAt, now)}使用过',
                            if (!item.isRelay && !item.name.contains(kind.device)) '${kind.device} · ${kind.browser}',
                            if (item.tokenLabel.isNotEmpty) '令牌「${item.tokenLabel}」',
                          ],
                          label:
                              '${item.name}${badge != null ? '（$badge）' : ''}，${mine ? '正在使用' : '${_ago(item.seenAt, now)}使用过'}',
                          onTap: () => _open(_DeviceSheet(access: access, id: item.id, mine: mine), item.name),
                        );
                      }(),
                  ],
                ],
              ),
            ),
            SettingAnchor(
              ids: const {'tokens', 'new-token'},
              child: SettingsSection(
                title: '访问令牌',
                note: '供命令行连接、添加中转服务器或无法扫码的新设备登录使用。令牌密文仅在新建或轮换重置时显示一次；撤销后，使用该令牌授权的设备将一并退出。',
                children: [
                  for (final item in visibleTokens)
                    () {
                      final seen = [
                        item.usedAt ?? 0,
                        for (final device in devices ?? const <DeviceInfo>[])
                          if (device.tokenId == item.id) device.seenAt,
                      ];
                      final used = seen.reduce((a, b) => a > b ? a : b);
                      return SettingsEntry(
                        icon: TapIcon.keyRound,
                        title: item.label,
                        badge: item.current ? '当前设备所用' : null,
                        meta: [
                          '${item.devices} 台设备',
                          used > 0 ? '${_ago(used, now)}使用过' : '尚未使用',
                          expiryText(item.expiresAt, now),
                        ],
                        label: '访问令牌 ${item.label}${item.current ? '（当前设备所用）' : ''}，${item.devices} 台设备',
                        onTap: () => _open(_TokenSheet(access: access, id: item.id), item.label),
                      );
                    }(),
                  SettingsEntry(icon: TapIcon.plus, title: '新建访问令牌', add: true, onTap: _openCreate),
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildCurrentDeviceFallbackCard(SettingsController controller, TapColors c, double k) {
    final local = controller.local.server;
    return SettingsSection(
      title: '当前设备',
      children: [
        SettingAnchor(
          ids: const {'remember'},
          radius: 0,
          child: SettingSwitch(
            title: '在此设备记住登录',
            note: '保存当前设备的登录凭据与未发送草稿；关闭后立即从本地清除',
            value: controller.servers.remembered(local.id),
            onChanged: (on) => controller.servers.setRemember(local.id, on),
          ),
        ),
        SettingAnchor(
          ids: const {'logout'},
          radius: 0,
          child: _askingSignOut
              ? _InlineSignOutConfirm(
                  busy: _leaving,
                  onCancel: () => setState(() => _askingSignOut = false),
                  onConfirm: () => unawaited(_confirmSignOut()),
                )
              : SettingRow(
                  title: '退出当前设备登录',
                  trailing: TapButton(
                    label: '退出登录',
                    small: true,
                    quietDanger: true,
                    onPressed: _leaving ? null : () => setState(() => _askingSignOut = true),
                  ),
                ),
        ),
      ],
    );
  }
}

class _InlineSignOutConfirm extends StatelessWidget {
  const _InlineSignOutConfirm({
    required this.busy,
    required this.onCancel,
    required this.onConfirm,
  });

  final bool busy;
  final VoidCallback onCancel;
  final VoidCallback onConfirm;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.symmetric(vertical: 10 * k, horizontal: setX * k),
      color: mix(c.destructive, 0.05, c.bg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10 * k,
        children: [
          Text(
            '确认退出当前设备登录？退出后当前设备不再接收推送，再次访问需重新验证。',
            style: TapText.sans(12.0714, height: 18.5, color: c.fg),
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            spacing: 8 * k,
            children: [
              TapButton(label: '取消', small: true, onPressed: busy ? null : onCancel),
              ArmedDangerButton(label: '确认退出', onPressed: busy ? null : onConfirm),
            ],
          ),
        ],
      ),
    );
  }
}

/// 退出當前設備登錄：網頁版先取消系統推送，再作廢當前設備在伺服器的裝置憑據並移除本地保存紀錄。
Future<void> signOut(SettingsController controller) async {
  final server = controller.local.server;
  final api = controller.localApi;
  await WebPush.instance.unsubscribe(api);
  var id = server.device;
  if (id.isEmpty) {
    try {
      final credential = await api.get<Map<String, dynamic>>('/credential');
      if (credential['kind'] == 'device') id = credential['id'] as String? ?? '';
    } catch (_) {}
  }
  if (id.isNotEmpty) {
    try {
      await api.delete<Object?>('/devices/${Uri.encodeComponent(id)}');
    } catch (_) {}
  }
  await controller.servers.remove(server.id);
}

/// 已授權設備或中轉節點詳情頁。
class _DeviceSheet extends StatefulWidget {
  const _DeviceSheet({required this.access, required this.id, required this.mine});

  final _Access access;
  final String id;
  final bool mine;

  @override
  State<_DeviceSheet> createState() => _DeviceSheetState();
}

class _DeviceSheetState extends State<_DeviceSheet> {
  String? _busy;
  final _errors = <String, String>{};

  Future<void> _run(String kind, Future<void> Function() action, {bool close = false}) async {
    setState(() {
      _busy = kind;
      _errors.remove(kind);
    });
    try {
      await action();
      await widget.access.reload();
      if (close && mounted) Navigator.of(context).maybePop();
    } catch (failure) {
      if (mounted) setState(() => _errors[kind] = '$failure');
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.read(context);
    final api = controller.localApi;
    return ListenableBuilder(
      listenable: widget.access,
      builder: (context, _) {
        final device = widget.access.devices?.where((item) => item.id == widget.id).firstOrNull;
        if (device == null) return const SizedBox.shrink();
        final kind = describeAgent(device.agent);
        final now = DateTime.now().millisecondsSinceEpoch;
        final at = '/devices/${Uri.encodeComponent(device.id)}';
        return CredScroll(
          children: [
            CredFacts(
              rows: [
                ('类型', device.isRelay ? '中转节点' : '${kind.device} · ${kind.browser}'),
                ('最近使用', widget.mine ? '正在使用（当前设备）' : _ago(device.seenAt, now)),
                ('授权于', dayText(device.createdAt, now)),
                if (device.tokenLabel.isNotEmpty) ('关联令牌', device.tokenLabel),
              ],
            ),
            RenameForm(
              label: '设备名称',
              value: device.name,
              limit: 60,
              busy: _busy == 'rename',
              onSave: (name) => _run('rename', () => api.patch<Object?>(at, {'name': name})),
            ),
            if (_errors['rename'] case final error?) FormError(error),
            DangerAction(
              label: widget.mine ? '退出当前设备' : (device.isRelay ? '移除此中转节点' : '撤销此设备授权'),
              confirm: widget.mine
                  ? '当前设备将退出登录，再次访问需重新输入访问令牌或扫码配对。'
                  : '「${device.name}」将立即退出登录且不再接收推送；使用同一访问令牌的其他设备不受影响。',
              busy: _busy == 'revoke',
              error: _errors['revoke'],
              onConfirm: () => widget.mine
                  ? _run('revoke', () => signOut(controller))
                  : _run('revoke', () => api.delete<Object?>(at), close: true),
            ),
          ],
        );
      },
    );
  }
}

/// 訪問令牌詳情頁：建立時間、有效期、授權設備數；修改有效期、輪換重置、重命名與撤銷此令牌（不提供既有密文查詢）。
class _TokenSheet extends StatefulWidget {
  const _TokenSheet({required this.access, required this.id});

  final _Access access;
  final String id;

  @override
  State<_TokenSheet> createState() => _TokenSheetState();
}

class _TokenSheetState extends State<_TokenSheet> {
  String? _busy;
  final _errors = <String, String>{};

  Future<void> _run(String kind, Future<void> Function() action, {bool close = false}) async {
    setState(() {
      _busy = kind;
      _errors.remove(kind);
    });
    try {
      await action();
      await widget.access.reload();
      if (close && mounted) Navigator.of(context).maybePop();
    } catch (failure) {
      if (mounted) setState(() => _errors[kind] = '$failure');
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.read(context);
    final api = controller.localApi;
    return ListenableBuilder(
      listenable: widget.access,
      builder: (context, _) {
        final access = widget.access.tokens?.where((item) => item.id == widget.id).firstOrNull;
        if (access == null) return const SizedBox.shrink();
        final now = DateTime.now().millisecondsSinceEpoch;
        final expires = access.expiresAt;
        final at = '/tokens/${Uri.encodeComponent(access.id)}';
        final devices = access.devices;
        return CredScroll(
          children: [
            CredFacts(
              rows: [
                ('新建于', access.createdAt != null ? dayText(access.createdAt!, now) : '早期（无记录）'),
                (
                  '有效期',
                  '${expiryText(expires, now)}${expires == null || expires == 0
                      ? ''
                      : expires <= now
                      ? '（${dayText(expires, now)} 到期）'
                      : '（至 ${dayText(expires, now)}）'}',
                ),
                ('关联设备', '$devices 台'),
                (
                  '最近直接使用',
                  access.usedAt != null
                      ? '${_ago(access.usedAt!, now)}${access.agent != null ? ' · ${describeAgent(access.agent).device}' : ''}'
                      : '尚未使用',
                ),
              ],
            ),
            _ExpiryForm(access: access, api: api, onChanged: widget.access.reload),
            _RotateTokenAction(
              access: access,
              controller: controller,
              onRotated: widget.access.reload,
            ),
            RenameForm(
              label: '令牌名称',
              value: access.label,
              limit: 100,
              busy: _busy == 'rename',
              onSave: (label) => _run('rename', () => api.patch<Object?>(at, {'label': label})),
            ),
            if (_errors['rename'] case final error?) FormError(error),
            DangerAction(
              label: '撤销此令牌',
              confirm:
                  (devices > 0 ? '使用此令牌授权的 $devices 台设备将一并退出登录' : '撤销后无法再使用此令牌登录') +
                  (access.current ? '（含当前设备，再次访问需使用其他访问令牌）。' : '。'),
              busy: _busy == 'revoke',
              error: _errors['revoke'],
              onConfirm: () => access.current
                  ? _run('revoke', () async {
                      await api.delete<Object?>(at);
                      await controller.servers.remove(controller.local.server.id);
                    })
                  : _run('revoke', () => api.delete<Object?>(at), close: true),
            ),
          ],
        );
      },
    );
  }
}

/// 輪換重置訪問令牌（`POST /tokens/{id}/rotate`）：確認後產生新密文並僅展示一次，舊令牌立即失效。
class _RotateTokenAction extends StatefulWidget {
  const _RotateTokenAction({
    required this.access,
    required this.controller,
    required this.onRotated,
  });

  final TokenInfo access;
  final SettingsController controller;
  final Future<void> Function() onRotated;

  @override
  State<_RotateTokenAction> createState() => _RotateTokenActionState();
}

class _RotateTokenActionState extends State<_RotateTokenAction> {
  var _confirming = false;
  var _busy = false;
  String? _rotatedSecret;
  String? _error;

  Future<void> _rotate() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final json = await widget.controller.localApi.post<Map<String, dynamic>>(
        '/tokens/${Uri.encodeComponent(widget.access.id)}/rotate',
        const {},
      );
      final nextSecret = _as<String>(json['token']) ?? '';
      // 若當前客戶端正以該原始令牌直接認證（無獨立 device id），同步更新本地保存的令牌以免立即斷線。
      final local = widget.controller.local.server;
      if (nextSecret.isNotEmpty && widget.access.current && local.device.isEmpty) {
        await widget.controller.servers.update(local.id, (s) => s.copyWith(token: nextSecret));
      }
      await widget.onRotated();
      if (!mounted) return;
      setState(() {
        _confirming = false;
        _rotatedSecret = nextSecret;
      });
    } catch (failure) {
      if (mounted) setState(() => _error = '$failure');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final secret = _rotatedSecret;
    if (secret != null && secret.isNotEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8 * k,
        children: [
          Semantics(
            liveRegion: true,
            child: Text(
              '已轮换生成新令牌，旧令牌已失效。新令牌仅在此处显示一次，请立即复制保存：',
              style: TapText.sans(12.0714, height: 18.5, weight: FontWeight.w500, color: c.success),
            ),
          ),
          CopyBox(text: secret, copyLabel: '复制令牌'),
        ],
      );
    }
    if (_confirming) {
      return Container(
        padding: EdgeInsets.symmetric(vertical: 12 * k, horizontal: 14 * k),
        decoration: BoxDecoration(
          color: mix(c.warning, 0.08, c.surface, space: MixSpace.oklab),
          border: Border.all(color: mix(c.warning, 0.4, c.border, space: MixSpace.oklab), width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 10 * k,
          children: [
            Text(
              '重新生成后旧令牌立即失效。已通过此令牌换取独立设备凭据的设备保持登录，直接使用旧令牌脚本或命令行的调用需替换为新令牌。',
              style: TapText.sans(12.0714, height: 18.8, color: c.fg),
            ),
            if (_error != null) FormError(_error!),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              spacing: 8 * k,
              children: [
                TapButton(label: '取消', onPressed: _busy ? null : () => setState(() => _confirming = false)),
                TapButton(
                  label: '确认轮换',
                  primary: true,
                  icon: TapIcon.refreshCw,
                  iconSize: 15,
                  busy: _busy,
                  onPressed: _busy ? null : _rotate,
                ),
              ],
            ),
          ],
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 8 * k,
      children: [
        TapButton(
          label: '轮换重置',
          icon: TapIcon.refreshCw,
          iconSize: 15,
          onPressed: () => setState(() {
            _error = null;
            _confirming = true;
          }),
        ),
        if (_error != null) FormError(_error!),
      ],
    );
  }
}

/// 修改有效期表單。
class _ExpiryForm extends StatefulWidget {
  const _ExpiryForm({required this.access, required this.api, required this.onChanged});

  final TokenInfo access;
  final Api api;
  final Future<void> Function() onChanged;

  @override
  State<_ExpiryForm> createState() => _ExpiryFormState();
}

class _ExpiryFormState extends State<_ExpiryForm> {
  var _editing = false;
  late String _validity;
  var _busy = false;
  String? _error;

  Future<void> _save() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.api.put<Object?>('/tokens/${Uri.encodeComponent(widget.access.id)}/expiry', {
        'validDays': validDays(_validity),
      });
      await widget.onChanged();
      if (mounted) setState(() => _editing = false);
    } catch (failure) {
      if (mounted) setState(() => _error = '$failure');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final c = TapTheme.colorsOf(context);
    final access = widget.access;
    final now = DateTime.now().millisecondsSinceEpoch;
    final expired = access.expiresAt != null && access.expiresAt != 0 && access.expiresAt! <= now;
    if (!_editing) {
      return Row(
        children: [
          TapButton(
            label: expired ? '延长有效期' : '修改有效期',
            icon: TapIcon.calendarClock,
            iconSize: 15,
            onPressed: () => setState(() {
              _validity = nearestValidity(access.expiresAt, now);
              _error = null;
              _editing = true;
            }),
          ),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10 * k,
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 6 * k,
          children: [
            Text(
              '新的有效期（从当前时间起算）',
              style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: c.fg2),
            ),
            SettingsSeg<String>(
              label: '新的有效期',
              value: _validity,
              options: validity,
              onChanged: (value) => setState(() => _validity = value),
            ),
          ],
        ),
        if (expired)
          CredLead(access.devices > 0 ? '延长后，此令牌与使用它授权的 ${access.devices} 台设备将恢复可用。' : '延长后，此令牌将恢复可用。'),
        if (_error != null) FormError(_error!),
        InlineActions(
          children: [
            TapButton(label: '保存有效期', primary: true, onPressed: _busy ? null : _save),
            TapButton(label: '取消', onPressed: () => setState(() => _editing = false)),
          ],
        ),
      ],
    );
  }
}

/// 可整段選取的文字與一鍵複製框（`.cred-secret`）。
class CopyBox extends StatefulWidget {
  const CopyBox({
    super.key,
    required this.text,
    this.copyLabel = '复制',
  });

  final String text;
  final String copyLabel;

  @override
  State<CopyBox> createState() => _CopyBoxState();
}

class _CopyBoxState extends State<CopyBox> {
  var _copied = false;

  @override
  void didUpdateWidget(covariant CopyBox oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text) _copied = false;
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.fromLTRB(14 * k, 10 * k, 10 * k, 10 * k),
      decoration: BoxDecoration(
        color: c.surface,
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
      ),
      child: Row(
        spacing: 10 * k,
        children: [
          Expanded(
            child: SelectableText(widget.text, style: TapText.mono(11.6071, height: 18.5714, color: c.fg)),
          ),
          TapButton(
            label: _copied ? '已复制' : widget.copyLabel,
            icon: _copied ? TapIcon.check : TapIcon.copy,
            iconSize: 15,
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: widget.text));
              if (mounted) setState(() => _copied = true);
            },
          ),
        ],
      ),
    );
  }
}

/// 新建訪問令牌表單（亦供共享資料夾 [AccessFor.kernel] 內嵌使用）。
class CreateTokenForm extends StatefulWidget {
  const CreateTokenForm({super.key, this.purpose = AccessFor.device, this.title, this.onCreated, this.onClosed});

  final AccessFor purpose;
  final ValueNotifier<String>? title;
  final FutureOr<void> Function(String label)? onCreated;
  final VoidCallback? onClosed;

  @override
  State<CreateTokenForm> createState() => _CreateTokenFormState();
}

class _CreateTokenFormState extends State<CreateTokenForm> {
  late final _label = TextEditingController(text: _inline ? '共享文件夹' : '');
  var _validity = 'forever';
  var _busy = false;
  String? _error;
  ({String token, int? expiresAt})? _created;

  bool get _inline => widget.purpose == AccessFor.kernel;

  @override
  void initState() {
    super.initState();
    _label.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _label.dispose();
    super.dispose();
  }

  Future<void> _create() async {
    final label = _label.text.trim();
    if (label.isEmpty || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final json = await SettingsScope.read(context).localApi
          .post<Map<String, dynamic>>('/tokens', {'label': label, 'validDays': validDays(_validity)});
      await widget.onCreated?.call(label);
      if (mounted) {
        setState(() => _created = (token: json['token'] as String? ?? '', expiresAt: _int(json['expiresAt'])));
        widget.title?.value = '访问令牌已新建';
      }
    } catch (failure) {
      if (mounted) setState(() => _error = '$failure');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _wrap(BuildContext context, List<Widget> children) => _inline
      ? Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 12 * cssPx(context), children: children)
      : CredScroll(children: children);

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final created = _created;
    if (created != null) {
      final now = DateTime.now().millisecondsSinceEpoch;
      final expiry = expiryText(created.expiresAt, now);
      return _wrap(context, [
        if (_inline)
          Text(
            '在另一台执行内核的「设置 → 访问与连接 → 服务器与连接」中添加本机，填写本机网址与下面的访问凭据。$expiry；此密文仅显示一次，请立即复制。',
            style: TapText.sans(12.0714, height: 19.3143, color: c.fg2),
          )
        else
          CredLead('令牌密文仅在此处显示一次，请立即复制保存（$expiry）。如需更换密文，可在令牌详情中执行轮换重置。'),
        CopyBox(text: created.token, copyLabel: '复制令牌'),
        if (_inline)
          InlineActions(
            children: [TapButton(label: '完成', onPressed: widget.onClosed)],
          )
        else
          TapButton(label: '完成', primary: true, block: true, onPressed: () => Navigator.of(context).maybePop()),
      ]);
    }
    return _wrap(context, [
      LabeledField(
        label: '名称',
        controller: _label,
        placeholder: _inline ? '例如：办公室的执行内核' : '例如：办公室电脑',
        maxLength: 100,
        onSubmitted: (_) => _create(),
      ),
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 6 * k,
        children: [
          Text(
            '有效期',
            style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: c.fg2),
          ),
          SettingsSeg<String>(
            label: '有效期',
            value: _validity,
            options: validity,
            onChanged: (value) => setState(() => _validity = value),
          ),
        ],
      ),
      if (_error != null) FormError(_error!),
      InlineActions(
        children: [
          TapButton(
            label: _inline ? '新建访问凭据' : '新建',
            primary: true,
            busy: _inline && _busy,
            onPressed: _busy || _label.text.trim().isEmpty ? null : _create,
          ),
          if (_inline) TapButton(label: '取消', onPressed: _busy ? null : widget.onClosed),
        ],
      ),
    ]);
  }
}

/// 掃碼授權新設備（亦供「局域网访问」的一鍵掃碼接入卡 [embeddedInCard] 與共享資料夾 [AccessFor.kernel] 共用）：
/// - 當用戶端目前經迴環位址（`127.0.0.1` 等）連線時，自動讀取伺服器 `listenAddress` 與 `lanAddresses`（桌面端同步參考本機服務狀態）：
///   - 若已監聽 `0.0.0.0` 或特定區域網／Tailscale IP：二維碼自動採用首個可達區域網／Tailscale 網址，多網卡時於二維碼上方提供膠囊切換；
///   - 若僅監聽 `127.0.0.1`：顯示行內提醒與「前往开启局域网访问」按鈕，絕不靜默編碼無效的 `127.0.0.1` 二維碼。
class PairDevice extends StatefulWidget {
  const PairDevice({
    super.key,
    this.purpose = AccessFor.device,
    this.onApproved,
    this.onClosed,
    this.autoStart = false,
    this.embeddedInCard = false,
    this.overrideListenAddress,
    this.overrideLanAddresses,
  });

  final AccessFor purpose;
  final ValueChanged<String>? onApproved;
  final VoidCallback? onClosed;

  /// 進入畫面後自動建立一次性配對（「局域网访问」頁的一鍵掃碼卡與共享資料夾）。
  final bool autoStart;

  /// 作為「局域网访问」第二張卡片（「手机与其他设备一键扫码接入」）呈現，附純瀏覽器網址複製按鈕。
  final bool embeddedInCard;

  /// 由外部（如「局域网访问」頁）即時傳入已讀取的監聽位址與網卡清單。
  final String? overrideListenAddress;
  final List<String>? overrideLanAddresses;

  @override
  State<PairDevice> createState() => _PairDeviceState();
}

class _PairDeviceState extends State<PairDevice> {
  late final SettingsController _controller = SettingsScope.read(context);
  ({String id, String code, String short, int expiresAt})? _pairing;

  String? _state;
  ({String name, String check})? _claim;
  final _name = TextEditingController();
  var _validity = 'forever';
  var _busy = false;
  var _error = '';
  String? _done;
  Timer? _expiry;
  Timer? _clock;

  LocalServiceStatus? _localServiceStatus;
  int _selectedEndpointIndex = 0;
  var _copiedUrl = false;
  Timer? _copyTimer;

  Api get _api => _controller.localApi;

  bool get _kernel => widget.purpose == AccessFor.kernel;

  @override
  void initState() {
    super.initState();
    _controller.local.listen(_message);
    _controller.local.onReady(_refresh);
    final addr = _controller.local.server.address;
    if (widget.overrideListenAddress == null && LocalService.supported && (addr.isEmpty || isLoopbackHost(addr))) {
      unawaited(_probeLocalService());
    }
    if (_kernel || widget.autoStart) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _canStartAuto()) unawaited(_start());
      });
    }
  }

  bool _canStartAuto() {
    if (!(_controller.localInfo?.can('pairing') ?? false) && !_kernel) return false;
    final targets = _resolveQrTargets();
    if (!_kernel && targets.onlyLoopback) return false;
    return true;
  }

  Future<void> _probeLocalService() async {
    try {
      final status = await LocalService().run(LocalServiceAction.status);
      if (!mounted) return;
      setState(() => _localServiceStatus = status);
    } catch (_) {}
  }

  @override
  void didUpdateWidget(covariant PairDevice oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.overrideListenAddress != oldWidget.overrideListenAddress) {
      _selectedEndpointIndex = 0;
      if (widget.autoStart && _pairing == null && !_busy && _canStartAuto()) {
        unawaited(_start());
      }
    }
  }

  @override
  void dispose() {
    _controller.local.unlisten(_message);
    _controller.local.offReady(_refresh);
    _expiry?.cancel();
    _clock?.cancel();
    _copyTimer?.cancel();
    _name.dispose();
    final pairing = _pairing;
    if (pairing != null) _cancel(pairing.id);
    super.dispose();
  }

  ({
    bool onlyLoopback,
    List<ReachableLanEndpoint> endpoints,
    String? directBaseUrl,
  }) _resolveQrTargets() {
    final listenAddr =
        widget.overrideListenAddress ??
        _controller.localInfo?.listenAddress ??
        _controller.local.info?.listenAddress ??
        _localServiceStatus?.address;
    final lanAddrs = <String>[];
    final seen = <String>{};
    for (final ip in [
      ...?widget.overrideLanAddresses,
      ...?_controller.localInfo?.lanAddresses,
      ...?_controller.local.info?.lanAddresses,
      ...?_localServiceStatus?.lanAddresses,
    ]) {
      final trimmed = ip.trim();
      if (trimmed.isNotEmpty && seen.add(trimmed)) lanAddrs.add(trimmed);
    }
    return resolvePairingQrTargets(
      clientServerAddress: _controller.local.server.address,
      listenAddress: listenAddr,
      lanAddresses: lanAddrs,
    );
  }

  void _message(Map<String, dynamic> message) {
    if (message['type'] == 'pairings') _refresh();
  }

  bool get _watching => _pairing != null && (_state == null || _state == 'waiting' || _state == 'claimed');

  Future<void> _refresh() async {
    final pairing = _pairing;
    if (pairing == null || !_watching) return;
    try {
      final json = await _api.get<Map<String, dynamic>>('/pairings/${Uri.encodeComponent(pairing.id)}');
      if (!mounted || _pairing?.id != pairing.id) return;
      final claim = json['claim'];
      setState(() {
        _state = json['state'] as String?;
        _claim = claim is Map ? (name: claim['name'] as String? ?? '', check: claim['check'] as String? ?? '') : null;
        if (_claim != null && _name.text.isEmpty) _name.text = _claim!.name;
      });
    } catch (_) {
      if (mounted && _pairing?.id == pairing.id) setState(() => _state = 'expired');
    }
  }

  Future<void> _cancel(String id) async {
    try {
      await _api.delete<Object?>('/pairings/${Uri.encodeComponent(id)}');
    } catch (_) {}
  }

  Future<void> _start() async {
    final previous = _pairing;
    if (previous != null) unawaited(_cancel(previous.id));
    setState(() {
      _busy = true;
      _error = '';
      _done = null;
      _state = null;
      _claim = null;
    });
    _name.clear();
    try {
      final phone = MediaQuery.sizeOf(context).shortestSide < 600;
      final json = await _api.post<Map<String, dynamic>>('/pairings', {'by': deviceName(phone: phone)});
      final pairing = (
        id: json['id'] as String,
        code: json['code'] as String? ?? '',
        short: json['short'] as String? ?? '',
        expiresAt: _int(json['expiresAt']) ?? 0,
      );
      if (!mounted) {
        unawaited(_cancel(pairing.id));
        return;
      }
      setState(() {
        _pairing = pairing;
        _state = 'waiting';
      });
      _expiry?.cancel();
      _expiry = Timer(
        Duration(milliseconds: (pairing.expiresAt - DateTime.now().millisecondsSinceEpoch).clamp(0, 1 << 31) + 500),
        _refresh,
      );
      _clock?.cancel();
      _clock = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } catch (failure) {
      if (mounted) setState(() => _error = '$failure');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _close() {
    final pairing = _pairing;
    if (pairing != null) unawaited(_cancel(pairing.id));
    _clock?.cancel();
    setState(() {
      _pairing = null;
      _state = null;
    });
    widget.onClosed?.call();
  }

  Future<void> _copyBaseUrl(String url) async {
    await Clipboard.setData(ClipboardData(text: url));
    if (!mounted) return;
    _copyTimer?.cancel();
    setState(() => _copiedUrl = true);
    _copyTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copiedUrl = false);
    });
  }

  Future<void> _approve() async {
    final pairing = _pairing;
    if (pairing == null) return;
    setState(() {
      _busy = true;
      _error = '';
    });
    try {
      final json = await _api.post<Map<String, dynamic>>('/pairings/${Uri.encodeComponent(pairing.id)}/approve', {
        'name': _name.text.trim(),
        'validDays': validDays(_validity),
      });
      final now = DateTime.now().millisecondsSinceEpoch;
      final name = json['name'] as String? ?? _name.text.trim();
      _clock?.cancel();
      if (!mounted) return;
      setState(() {
        _done = _kernel
            ? '已允许「$name」连接本机（${expiryText(_int(json['expiresAt']), now)}）'
            : '已授权「$name」登录，已签发独立设备凭据（${expiryText(_int(json['expiresAt']), now)}）';
        _pairing = null;
        _state = null;
      });
      widget.onApproved?.call(name);
    } catch (failure) {
      if (mounted) setState(() => _error = '$failure');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _reject() async {
    final pairing = _pairing;
    if (pairing == null) return;
    try {
      await _api.post<Object?>('/pairings/${Uri.encodeComponent(pairing.id)}/reject', {});
    } catch (_) {}
    _clock?.cancel();
    if (!mounted) return;
    setState(() {
      _pairing = null;
      _state = null;
      _error = _kernel ? '已拒绝该执行内核的配对请求。如需添加，请重新生成配对码。' : '已拒绝该设备请求。如需授权自己的设备，请重新生成二维码。';
    });
  }

  Widget _endpointSelectorPills(BuildContext context, List<ReachableLanEndpoint> endpoints, int selectedIndex) {
    if (endpoints.length <= 1) return const SizedBox.shrink();
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Wrap(
      spacing: 6 * k,
      runSpacing: 6 * k,
      children: [
        for (final (idx, ep) in endpoints.indexed)
          () {
            final selected = idx == selectedIndex;
            return FocusTap(
              onTap: () => setState(() {
                _selectedEndpointIndex = idx;
                _copiedUrl = false;
              }),
              radius: TapSizes.radiusPill,
              unit: k,
              child: Semantics(
                container: true,
                inMutuallyExclusiveGroup: true,
                checked: selected,
                button: true,
                label: ep.pillLabel,
                excludeSemantics: true,
                onTap: () => setState(() {
                  _selectedEndpointIndex = idx;
                  _copiedUrl = false;
                }),
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => setState(() {
                    _selectedEndpointIndex = idx;
                    _copiedUrl = false;
                  }),
                  child: Container(
                    padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 4 * k),
                    decoration: BoxDecoration(
                      color: selected ? c.brandSoft : c.surface,
                      border: Border.all(color: selected ? c.brand : c.border, width: k),
                      borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                    ),
                    child: Text(
                      ep.pillLabel,
                      style: TapText.mono(
                        11.1429,
                        height: 16.5,
                        weight: selected ? FontWeight.w600 : FontWeight.w400,
                        color: selected ? c.brand : c.fg2,
                      ),
                    ),
                  ),
                ),
              ),
            );
          }(),
      ],
    );
  }

  Widget _loopbackOnlyWarningBanner(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final k = cssPx(context);
    final opener = SectionOpener.of(context);
    final textColor = mix(c.warning, theme.dark ? 0.85 : 0.72, c.fg, space: MixSpace.oklab);
    return Container(
      padding: EdgeInsets.symmetric(vertical: 10 * k, horizontal: 12 * k),
      decoration: BoxDecoration(
        color: mix(c.warning, theme.dark ? 0.14 : 0.10, c.surface, space: MixSpace.oklab),
        border: Border.all(color: mix(c.warning, 0.42, c.border, space: MixSpace.oklab), width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: Wrap(
        spacing: 10 * k,
        runSpacing: 8 * k,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 8 * k,
            children: [
              TapIconView(TapIcon.triangleAlert, size: 15 * k, color: c.warning),
              Flexible(
                child: Text(
                  '当前主机仅监听 127.0.0.1，其他设备无法直接扫码连接',
                  style: TapText.sans(12.0714, height: 18.5, weight: FontWeight.w500, color: textColor),
                ),
              ),
            ],
          ),
          if (opener != null)
            TapButton(
              label: '前往开启局域网访问',
              small: true,
              primary: true,
              onPressed: () => opener(SectionId.lan),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    SettingsScope.of(context);
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final pairing = _pairing;
    final claim = _claim;
    final expired = _state == 'expired';
    final text = TapText.sans(12.0714, height: 19.3143, color: c.fg2);
    final done = _done;
    final localServer = _controller.local.server;
    final cannotGenerateLegacyQr = localServer.address.isEmpty || localServer.usesBridgedRoute;
    final targets = _resolveQrTargets();
    final endpoints = targets.endpoints;
    final safeIdx = endpoints.isEmpty ? 0 : (_selectedEndpointIndex < endpoints.length ? _selectedEndpointIndex : 0);
    final selectedBaseUrl = endpoints.isNotEmpty ? endpoints[safeIdx].url : targets.directBaseUrl;

    if (_kernel) {
      return _kernelPanel(
        context,
        qr: !cannotGenerateLegacyQr && !targets.onlyLoopback && selectedBaseUrl != null,
        baseUrl: selectedBaseUrl,
      );
    }

    if (widget.embeddedInCard) {
      return _buildEmbeddedLanCard(
        context,
        c: c,
        k: k,
        text: text,
        endpoints: endpoints,
        selectedIndex: safeIdx,
        selectedBaseUrl: selectedBaseUrl,
      );
    }

    Widget panel;
    if (cannotGenerateLegacyQr) {
      panel = Text('请在服务器本机或原网址生成二维码', style: text);
    } else if (targets.onlyLoopback) {
      panel = _loopbackOnlyWarningBanner(context);
    } else if (selectedBaseUrl == null) {
      panel = Text('当前主机已开启对外监听，但尚未检测到可用的局域网或 Tailscale IPv4 地址。', style: text);
    } else if (pairing == null) {
      panel = Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 10 * k,
        runSpacing: 10 * k,
        children: [
          if (done != null)
            Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 6 * k,
              children: [
                TapIconView(TapIcon.check, size: 15, stroke: 2, color: c.success),
                Flexible(child: Text(done, style: text)),
              ],
            ),
          TapButton(
            label: done != null ? '继续授权新设备' : '生成二维码',
            icon: TapIcon.qrCode,
            iconSize: 15,
            busy: _busy,
            onPressed: _busy ? null : _start,
          ),
        ],
      );
    } else if (expired) {
      panel = Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 10 * k,
        runSpacing: 10 * k,
        children: [
          Text('二维码已失效', style: text),
          TapButton(label: '重新生成', icon: TapIcon.rotateCcw, iconSize: 15, onPressed: _start),
        ],
      );
    } else if (claim == null) {
      final left = ((pairing.expiresAt - DateTime.now().millisecondsSinceEpoch) / 1000).round().clamp(0, 1 << 30);
      final short = pairing.short.length > 4
          ? '${pairing.short.substring(0, 4)}-${pairing.short.substring(4)}'
          : pairing.short;
      panel = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 12 * k,
        children: [
          if (endpoints.length > 1) _endpointSelectorPills(context, endpoints, safeIdx),
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 18 * k,
            runSpacing: 18 * k,
            children: [
              QrCodeView(
                text: '$selectedBaseUrl/#/pair/${pairing.code}',
                size: 184,
                label: '使用手机相机扫描此配对二维码（$selectedBaseUrl）',
              ),
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: 280 * k),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 6 * k,
                  children: [
                    Text(
                      '使用手机或新设备扫码',
                      style: TapText.sans(13, height: 20.8, weight: FontWeight.w600, color: c.fg),
                    ),
                    Text(
                      selectedBaseUrl,
                      style: TapText.mono(11.1429, height: 16.5, color: c.mutedFg),
                    ),
                    Text.rich(
                      TextSpan(
                        children: [
                          const TextSpan(text: '也可在登录页选择「用配对码登录」，输入'),
                          WidgetSpan(
                            alignment: PlaceholderAlignment.middle,
                            child: Container(
                              margin: EdgeInsets.only(left: 4 * k),
                              padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: k),
                              decoration: BoxDecoration(
                                color: c.muted,
                                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                              ),
                              child: Text(
                                short,
                                style: TapText.mono(12.0714, color: c.fg).copyWith(letterSpacing: 12.0714 * 0.08),
                              ),
                            ),
                          ),
                        ],
                      ),
                      style: text,
                    ),
                    Text(
                      '${left ~/ 60}:${(left % 60).toString().padLeft(2, '0')} 后失效',
                      style: text.copyWith(color: c.mutedFg, fontFeatures: const [FontFeature.tabularFigures()]),
                    ),
                    InlineActions(
                      children: [
                        TapTextButton(label: '刷新配对码', icon: TapIcon.refreshCw, onPressed: _busy ? null : _start),
                        TapTextButton(label: '取消', onPressed: _close),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
      );
    } else {
      panel = _claimPanel(context, claim);
    }
    return SettingsSection(
      title: '扫码授权新设备',
      card: false,
      note: '配对二维码 5 分钟内有效且仅限单次使用，不包含长期令牌。新设备扫码后，在此核对四位数字一致再点击允许，系统将为该设备签发独立凭据。',
      children: [
        Padding(
          padding: EdgeInsets.symmetric(horizontal: (setX + 1) * k),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 10 * k,
            children: [panel, if (_error.isNotEmpty) FormError(_error)],
          ),
        ),
      ],
    );
  }

  Widget _buildEmbeddedLanCard(
    BuildContext context, {
    required TapColors c,
    required double k,
    required TextStyle text,
    required List<ReachableLanEndpoint> endpoints,
    required int selectedIndex,
    required String? selectedBaseUrl,
  }) {
    final canPairing = _controller.localInfo?.can('pairing') ?? false;
    final pairing = _pairing;
    final claim = _claim;
    final expired = _state == 'expired';
    final baseUrl = selectedBaseUrl ?? '';

    Widget content;
    if (baseUrl.isEmpty) {
      content = Text('尚未检测到可用的局域网或 Tailscale 访问地址。', style: settingsNoteStyle(c));
    } else if (!canPairing) {
      content = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 10 * k,
        children: [
          if (endpoints.length > 1) _endpointSelectorPills(context, endpoints, selectedIndex),
          CopyBox(text: baseUrl, copyLabel: '复制地址'),
        ],
      );
    } else if (claim != null) {
      content = _claimPanel(context, claim);
    } else if (pairing == null || expired) {
      content = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 10 * k,
        children: [
          if (endpoints.length > 1) _endpointSelectorPills(context, endpoints, selectedIndex),
          if (_done != null)
            Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 6 * k,
              children: [
                TapIconView(TapIcon.check, size: 15, stroke: 2, color: c.success),
                Flexible(child: Text(_done!, style: text)),
              ],
            ),
          if (expired) Text('配对码已过期，请点击下方按钮刷新。', style: text),
          Wrap(
            spacing: 8 * k,
            runSpacing: 8 * k,
            children: [
              TapButton(
                label: _busy ? '正在生成配对码…' : '刷新配对码',
                icon: TapIcon.qrCode,
                primary: true,
                small: true,
                busy: _busy,
                onPressed: _busy ? null : _start,
              ),
              TapButton(
                label: _copiedUrl ? '已复制' : '复制地址',
                icon: _copiedUrl ? TapIcon.check : TapIcon.copy,
                small: true,
                onPressed: () => _copyBaseUrl(baseUrl),
              ),
            ],
          ),
        ],
      );
    } else {
      final left = ((pairing.expiresAt - DateTime.now().millisecondsSinceEpoch) / 1000).round().clamp(0, 1 << 30);
      final short = pairing.short.length > 4
          ? '${pairing.short.substring(0, 4)}-${pairing.short.substring(4)}'
          : pairing.short;
      content = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 12 * k,
        children: [
          if (endpoints.length > 1) _endpointSelectorPills(context, endpoints, selectedIndex),
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 16 * k,
            runSpacing: 14 * k,
            children: [
              QrCodeView(
                text: '$baseUrl/#/pair/${pairing.code}',
                size: 156,
                label: '一键扫码配对二维码（$baseUrl）',
              ),
              ConstrainedBox(
                constraints: BoxConstraints(minWidth: 180 * k, maxWidth: 320 * k),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 8 * k,
                  children: [
                    Text(
                      '使用手机相机或 Tap Code 客户端扫码',
                      style: TapText.sans(12.5357, height: 18.8, weight: FontWeight.w600, color: c.fg),
                    ),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 8 * k,
                      children: [
                        Text('配对码', style: settingsNoteStyle(c)),
                        Container(
                          padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: 2 * k),
                          decoration: BoxDecoration(
                            color: c.muted,
                            borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                          ),
                          child: Text(
                            short,
                            style: TapText.mono(
                              13,
                              weight: FontWeight.w600,
                              color: c.fg,
                            ).copyWith(letterSpacing: 13 * 0.08),
                          ),
                        ),
                      ],
                    ),
                    Text(
                      '${left ~/ 60}:${(left % 60).toString().padLeft(2, '0')} 后失效 · 单次有效',
                      style: settingsNoteStyle(c).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                    ),
                    Text(baseUrl, style: TapText.mono(11.1429, color: c.mutedFg)),
                    Wrap(
                      spacing: 8 * k,
                      runSpacing: 8 * k,
                      children: [
                        TapButton(
                          label: '刷新配对码',
                          icon: TapIcon.refreshCw,
                          small: true,
                          busy: _busy,
                          onPressed: _busy ? null : _start,
                        ),
                        TapButton(
                          label: _copiedUrl ? '已复制' : '复制地址',
                          icon: _copiedUrl ? TapIcon.check : TapIcon.copy,
                          small: true,
                          onPressed: () => _copyBaseUrl(baseUrl),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
      );
    }

    return SettingsSection(
      title: '手机与其他设备一键扫码接入',
      note: '扫码后在此页核对四位数字并点击允许，即可自动完成设备授权。',
      children: [
        Padding(
          padding: EdgeInsets.all(setX * k),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 10 * k,
            children: [content, if (_error.isNotEmpty) FormError(_error)],
          ),
        ),
      ],
    );
  }

  /// 認領後的四位核對數字確認面板。
  Widget _claimPanel(BuildContext context, ({String name, String check}) claim) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return ConstrainedBox(
      constraints: BoxConstraints(maxWidth: 420 * k),
      child: Semantics(
        liveRegion: true,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 12 * k,
          children: [
            Text.rich(
              TextSpan(
                children: [
                  TextSpan(
                    text: claim.name,
                    style: TextStyle(fontWeight: tapWeight(FontWeight.w600)),
                  ),
                  TextSpan(text: _kernel ? ' 请求添加本机。请核对对方页面显示的数字是否为' : ' 请求登录。请核对对方屏幕上显示的数字是否为'),
                  TextSpan(
                    text: ' ${claim.check}',
                    style: TapText.mono(
                      16.7143,
                      weight: FontWeight.w600,
                      color: c.fg,
                    ).copyWith(letterSpacing: 16.7143 * 0.14),
                  ),
                ],
              ),
              style: TapText.sans(12.5357, height: 20.0571, color: c.fg),
            ),
            LabeledField(label: '设备名称', controller: _name, maxLength: 64),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 6 * k,
              children: [
                Text(
                  '凭据有效期',
                  style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: c.fg2),
                ),
                SettingsSeg<String>(
                  label: '凭据有效期',
                  value: _validity,
                  options: validity,
                  onChanged: (value) => setState(() => _validity = value),
                ),
              ],
            ),
            Wrap(
              spacing: 8 * k,
              runSpacing: 8 * k,
              children: [
                TapButton(
                  label: '数字一致，允许',
                  primary: true,
                  icon: TapIcon.check,
                  iconSize: 15,
                  iconStroke: 2,
                  busy: _busy,
                  onPressed: _busy ? null : _approve,
                ),
                TapButton(label: '拒绝', icon: TapIcon.x, iconSize: 15, onPressed: _busy ? null : _reject),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// 共享文件夹裡的配對（[AccessFor.kernel]）。
  Widget _kernelPanel(BuildContext context, {required bool qr, required String? baseUrl}) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final pairing = _pairing;
    final claim = _claim;
    final text = TapText.sans(12.0714, height: 19.3143, color: c.fg2);
    final Widget panel;
    if (pairing == null && _busy) {
      panel = Row(
        spacing: 8 * k,
        children: [
          Spinner(size: 14 * k, color: c.mutedFg),
          Text('正在生成配对码…', style: text),
        ],
      );
    } else if (pairing == null || _state == 'expired') {
      panel = InlineActions(
        children: [
          if (pairing != null) Text('配对码已失效', style: text),
          TapButton(
            label: '重新生成配对码',
            icon: TapIcon.rotateCcw,
            iconSize: 15,
            busy: _busy,
            onPressed: _busy ? null : _start,
          ),
          TapTextButton(label: '取消', onPressed: _close),
        ],
      );
    } else if (claim == null) {
      final left = ((pairing.expiresAt - DateTime.now().millisecondsSinceEpoch) / 1000).round().clamp(0, 1 << 30);
      final short = pairing.short.length > 4
          ? '${pairing.short.substring(0, 4)}-${pairing.short.substring(4)}'
          : pairing.short;
      final info = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 6 * k,
        children: [
          Text(
            '配对码',
            style: TapText.sans(12.0714, height: 18.0, weight: FontWeight.w500, color: c.mutedFg),
          ),
          Semantics(
            label: '配对码 $short',
            excludeSemantics: true,
            child: Text(
              short,
              style: TapText.mono(
                20.4286,
                weight: FontWeight.w600,
                color: c.fg,
              ).copyWith(letterSpacing: 20.4286 * 0.12),
            ),
          ),
          Text(
            '在另一台执行内核的「设置 → 访问与连接 → 服务器与连接」中点击「添加服务器」，填写当前主机网址与此配对码。'
            '${qr ? '对方的客户端应用也可点击「扫描二维码」直接扫描。' : ''}',
            style: text,
          ),
          Text(
            '${left ~/ 60}:${(left % 60).toString().padLeft(2, '0')} 后失效 · 单次有效',
            style: text.copyWith(color: c.mutedFg, fontFeatures: const [FontFeature.tabularFigures()]),
          ),
          TapTextButton(label: '取消', onPressed: _close),
        ],
      );
      panel = !qr || baseUrl == null
          ? info
          : LayoutBuilder(
              builder: (context, box) {
                final code = QrCodeView(
                  text: '$baseUrl/#/pair/${pairing.code}',
                  size: 160,
                  label: '本机的配对二维码',
                );
                if (box.maxWidth >= 420 * k) {
                  return Row(
                    spacing: 18 * k,
                    children: [
                      code,
                      Expanded(child: info),
                    ],
                  );
                }
                return Column(crossAxisAlignment: CrossAxisAlignment.start, spacing: 14 * k, children: [code, info]);
              },
            );
    } else {
      panel = _claimPanel(context, claim);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10 * k,
      children: [panel, if (_error.isNotEmpty) FormError(_error)],
    );
  }
}
