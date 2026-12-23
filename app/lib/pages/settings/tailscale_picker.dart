// 按需從本機 Tailscale 讀取線上機器清單（`GET /api/v1/servers/tailscale-peers`）：
// - 僅在使用者主動點擊「从 Tailscale 选择」時呼叫一次本機 `tailscale status --json`，不掃描遠端連接埠、不背景輪詢；
// - 點選機器預設填入 `http://<Tailscale-IP>:3001`（使用者可自由修改連接埠）；
// - 若該機器具備 MagicDNS HTTPS 名稱（`https://<dnsName>`），提供一鍵切換至 HTTPS 網域或切回 IP:3001 的快捷列。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../theme/color_mix.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/metric_cards.dart' show MetricPill, MetricTone;

class TailscalePeerInfo {
  const TailscalePeerInfo({
    required this.name,
    required this.hostName,
    required this.os,
    required this.defaultUrl,
    this.ipv4,
    this.ipv6,
    this.dnsName,
    this.httpsUrl,
    this.alreadyAdded = false,
  });

  factory TailscalePeerInfo.fromJson(Map<String, dynamic> json) => TailscalePeerInfo(
    name: json['name'] is String ? (json['name'] as String).trim() : '',
    hostName: json['hostName'] is String ? (json['hostName'] as String).trim() : '',
    os: json['os'] is String ? (json['os'] as String).trim() : '',
    ipv4: json['ipv4'] is String ? (json['ipv4'] as String).trim() : null,
    ipv6: json['ipv6'] is String ? (json['ipv6'] as String).trim() : null,
    dnsName: json['dnsName'] is String ? (json['dnsName'] as String).trim() : null,
    defaultUrl: json['defaultUrl'] is String ? (json['defaultUrl'] as String).trim() : '',
    httpsUrl: json['httpsUrl'] is String ? (json['httpsUrl'] as String).trim() : null,
    alreadyAdded: json['alreadyAdded'] == true,
  );

  final String name;
  final String hostName;
  final String os;
  final String? ipv4;
  final String? ipv6;
  final String? dnsName;
  final String defaultUrl;
  final String? httpsUrl;
  final bool alreadyAdded;

  String get displayIp => ipv4 ?? ipv6 ?? defaultUrl;

  String get osLabel {
    final lower = os.toLowerCase();
    if (lower.contains('mac') || lower == 'darwin') return 'macOS';
    if (lower.contains('win')) return 'Windows';
    if (lower.contains('linux')) return 'Linux';
    return os;
  }
}

/// 操控 Tailscale 線上機器面板的狀態控制器：讓「从 Tailscale 选择」觸發鈕能放在網址標題列右側，
/// 而展開清單與 HTTPS／IP 快捷切換列畫在網址輸入框下方，不影響預設折疊時的欄位垂直高度。
class TailscalePickerController extends ChangeNotifier {
  var open = false;
  var loading = false;
  String state = '';
  String? reason;
  List<TailscalePeerInfo> peers = const [];
  TailscalePeerInfo? pickedPeer;
  var _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  void _emit() {
    if (!_disposed) notifyListeners();
  }

  Future<void> toggleOrReload(Api api, {bool forceReload = false}) async {
    if (open && !forceReload) {
      open = false;
      _emit();
      return;
    }
    open = true;
    loading = true;
    reason = null;
    _emit();
    try {
      final res = await api.get<Map<String, dynamic>>('/servers/tailscale-peers');
      state = res['state'] is String ? res['state'] as String : 'unverified';
      reason = res['reason'] is String ? res['reason'] as String : null;
      final rawPeers = res['peers'];
      peers = [
        if (rawPeers is List)
          for (final item in rawPeers)
            if (item is Map) TailscalePeerInfo.fromJson(item.cast<String, dynamic>()),
      ].where((p) => p.name.isNotEmpty && p.defaultUrl.isNotEmpty).toList();
    } catch (error) {
      state = 'unverified';
      reason = error is ApiError ? error.message : '无法读取本机 Tailscale 在线设备';
      peers = const [];
    } finally {
      loading = false;
      _emit();
    }
  }

  void pick(TailscalePeerInfo peer, ValueChanged<String> onPickUrl) {
    pickedPeer = peer;
    open = false;
    onPickUrl(peer.defaultUrl);
    _emit();
  }
}

/// 放在網址欄位標題列右側的輕量觸發按鈕（高 ≤ 17.4，不撐高預設表單列高）。
class TailscaleTriggerLink extends StatelessWidget {
  const TailscaleTriggerLink({super.key, required this.controller, required this.api, this.disabled = false});

  final TailscalePickerController controller;
  final Api api;
  final bool disabled;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final c = TapTheme.colorsOf(context);
        final k = cssPx(context);
        final active = controller.open;
        return FocusTap(
          onTap: disabled ? null : () => unawaited(controller.toggleOrReload(api)),
          radius: TapSizes.radiusSm * k,
          unit: k,
          child: Semantics(
            container: true,
            button: true,
            label: active ? '收起 Tailscale 在线机器' : '从 Tailscale 选择',
            excludeSemantics: true,
            onTap: disabled ? null : () => unawaited(controller.toggleOrReload(api)),
            child: MouseRegion(
              cursor: disabled ? SystemMouseCursors.basic : SystemMouseCursors.click,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: disabled ? null : () => unawaited(controller.toggleOrReload(api)),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 4 * k,
                  children: [
                    if (controller.loading)
                      Spinner(size: 11 * k, color: c.brand)
                    else
                      TapIconView(TapIcon.network, size: 12 * k, color: disabled ? c.mutedFg : c.brand),
                    Text(
                      active ? '收起 Tailscale 列表' : '从 Tailscale 选择',
                      style: TapText.sans(
                        11.1429,
                        height: 17.4107,
                        weight: FontWeight.w500,
                        color: disabled ? c.mutedFg : c.brand,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 畫在網址輸入框下方的展開清單與已選機器的 IP:3001 / HTTPS 網域一鍵切換列；預設未點開時為空元件（零高度）。
class TailscalePeerPanel extends StatelessWidget {
  const TailscalePeerPanel({
    super.key,
    required this.controller,
    required this.api,
    required this.urlController,
    required this.onPickUrl,
    this.disabled = false,
  });

  final TailscalePickerController controller;
  final Api api;
  final TextEditingController urlController;
  final ValueChanged<String> onPickUrl;
  final bool disabled;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([controller, urlController]),
      builder: (context, _) {
        final c = TapTheme.colorsOf(context);
        final k = cssPx(context);
        final picked = controller.pickedPeer;
        final currentUrl = urlController.text.trim();
        final matchesPicked =
            picked != null &&
            picked.httpsUrl != null &&
            (currentUrl == picked.defaultUrl || currentUrl == picked.httpsUrl);
        if (!controller.open && !matchesPicked) {
          return const SizedBox.shrink();
        }

        return Padding(
          padding: EdgeInsets.only(top: 8 * k),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8 * k,
            children: [
              if (matchesPicked)
                _ProtocolToggleChip(
                  peer: picked,
                  usingHttps: currentUrl == picked.httpsUrl,
                  disabled: disabled,
                  onToggle: () {
                    final next = currentUrl == picked.httpsUrl ? picked.defaultUrl : picked.httpsUrl!;
                    onPickUrl(next);
                  },
                ),
              if (controller.open)
                Container(
                  padding: EdgeInsets.all(10 * k),
                  decoration: BoxDecoration(
                    color: c.surface,
                    border: Border.all(color: c.border, width: k),
                    borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 8 * k,
                    children: [
                      Row(
                        children: [
                          TapIconView(TapIcon.network, size: 14 * k, color: c.brand),
                          SizedBox(width: 6 * k),
                          Expanded(
                            child: Text(
                              '本机 Tailscale 在线设备（仅读取本地状态，不探测端口）',
                              style: TapText.sans(11.6071, height: 17.0, weight: FontWeight.w600, color: c.fg),
                            ),
                          ),
                          TapTextButton(
                            label: '刷新',
                            icon: TapIcon.rotateCw,
                            size: 11.1429,
                            onPressed: controller.loading || disabled
                                ? null
                                : () => unawaited(controller.toggleOrReload(api, forceReload: true)),
                          ),
                        ],
                      ),
                      if (controller.loading)
                        Padding(
                          padding: EdgeInsets.symmetric(vertical: 8 * k),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            spacing: 8 * k,
                            children: [
                              Spinner(size: 14 * k, color: c.mutedFg),
                              Text('正在读取本机 Tailscale 状态…', style: TapText.sans(11.6071, color: c.mutedFg)),
                            ],
                          ),
                        )
                      else if (controller.state != 'ready')
                        Text(
                          controller.reason ?? '本机 Tailscale 当前不可用，请手动输入目标服务器地址。',
                          style: TapText.sans(11.6071, height: 17.5, color: c.mutedFg),
                        )
                      else if (controller.peers.isEmpty)
                        Text(
                          '当前 Tailscale 网络中没有其他在线桌面或服务器设备。',
                          style: TapText.sans(11.6071, height: 17.5, color: c.mutedFg),
                        )
                      else
                        ConstrainedBox(
                          constraints: BoxConstraints(maxHeight: 210 * k),
                          child: SingleChildScrollView(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              spacing: 6 * k,
                              children: [
                                for (final peer in controller.peers)
                                  _PeerRow(
                                    peer: peer,
                                    disabled: disabled,
                                    onTap: () => controller.pick(peer, onPickUrl),
                                  ),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

class _PeerRow extends StatelessWidget {
  const _PeerRow({required this.peer, required this.disabled, required this.onTap});

  final TailscalePeerInfo peer;
  final bool disabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return FocusTap(
      onTap: disabled ? null : onTap,
      radius: TapSizes.radiusSm * k,
      unit: k,
      child: Semantics(
        container: true,
        button: true,
        label: '选择 Tailscale 设备 ${peer.name}，${peer.displayIp}',
        excludeSemantics: true,
        onTap: disabled ? null : onTap,
        child: MouseRegion(
          cursor: disabled ? SystemMouseCursors.basic : SystemMouseCursors.click,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: disabled ? null : onTap,
            child: Container(
              padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 8 * k),
              decoration: BoxDecoration(
                color: c.bg,
                border: Border.all(color: c.border, width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              child: Row(
                spacing: 8 * k,
                children: [
                  TapIconView(TapIcon.server, size: 14 * k, color: c.brand),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          spacing: 6 * k,
                          children: [
                            Flexible(
                              child: Text(
                                peer.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TapText.sans(12.0714, height: 17.5, weight: FontWeight.w600, color: c.fg),
                              ),
                            ),
                            if (peer.osLabel.isNotEmpty)
                              MetricPill(text: peer.osLabel, tone: MetricTone.neutral, compact: true),
                            if (peer.alreadyAdded)
                              const MetricPill(text: '已添加中转', tone: MetricTone.brand, compact: true),
                          ],
                        ),
                        Text(
                          peer.defaultUrl,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.mono(10.6786, height: 15.5, color: c.mutedFg),
                        ),
                      ],
                    ),
                  ),
                  Text(
                    '填入',
                    style: TapText.sans(11.1429, weight: FontWeight.w500, color: c.brand),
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

class _ProtocolToggleChip extends StatelessWidget {
  const _ProtocolToggleChip({
    required this.peer,
    required this.usingHttps,
    required this.disabled,
    required this.onToggle,
  });

  final TailscalePeerInfo peer;
  final bool usingHttps;
  final bool disabled;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 6 * k),
      decoration: BoxDecoration(
        color: mix(c.brand, 0.06, c.surface, space: MixSpace.oklab),
        border: Border.all(
          color: mix(c.brand, 0.28, c.border, space: MixSpace.oklab),
          width: k,
        ),
        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
      ),
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 8 * k,
        runSpacing: 4 * k,
        children: [
          Text(
            usingHttps
                ? '已选「${peer.name}」HTTPS 域名（需对方开启 Tailscale Serve）'
                : '已选「${peer.name}」默认端口 3001（若非 3001 可在上方直接修改）',
            style: TapText.sans(11.1429, height: 16.5, color: c.fg2),
          ),
          TapTextButton(
            label: usingHttps ? '改用 Tailscale IP:3001' : '改用 HTTPS 域名',
            size: 11.1429,
            onPressed: disabled ? null : onToggle,
          ),
        ],
      ),
    );
  }
}
