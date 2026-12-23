// 設定的「执行机器」：主機、執行身分、終端、執行內核與模型價格管理（本機、直連與中轉皆可就地管理）。
// 本機記憶體保護與成員記憶體上限已獨立至「内存管理」（memory_page.dart）；CLI 的設定在「Agent」。
// 屬於目前所選的伺服器。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../logic/agent_kinds.dart' show isShell;
import '../../logic/model_prices.dart' show PriceStatus;
import '../../logic/settings_nav.dart' show agentLabel;
import '../../theme/theme.dart';
import '../../ui/controls.dart' show mix;
import '../../ui/form.dart' show cssPx;
import '../usage_sheet.dart' show UsageModelPrices;
import 'parts.dart';
import 'settings.dart';

export 'memory_page.dart' show MemoryGuardSection;

class MachinePage extends StatelessWidget {
  const MachinePage({super.key});

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.of(context);
    final c = TapTheme.colorsOf(context);
    final info = controller.scopedInfo!;
    final shell = info.agents.where((agent) => isShell(agent.id)).firstOrNull;
    final user = info.user;
    final backend = info.backendId;
    final showPrices = info.can('prices') && controller.relayUnavailable == null;
    final machineSection = SettingsSection(
      title: '执行机器',
      note: user == null
          ? null
          : user.root
          ? Text(
              '执行内核以 root 运行：持有访问凭据的人能以 root 身份执行任何命令，等于整台机器的控制权。自己部署时建议以普通用户执行 scripts/tap-code.sh install，执行内核只听本机，再经 HTTPS 反向代理、Tailscale 或 SSH 隧道连进来。',
              style: settingsNoteStyle(c).copyWith(color: mix(c.warning, 0.75, c.fg)),
            )
          : '持有访问凭据的人能以 ${user.name ?? '这个用户'} 的身份执行任何命令（终端与 CLI 能碰到的文件、网络）。执行内核只应听本机，经 HTTPS 反向代理、Tailscale 或 SSH 隧道连进来。',
      children: [
        if (info.host case final host? when host.isNotEmpty)
          SettingAnchor(
            ids: const {'host'},
            radius: 0,
            child: FactRow(label: '主机', value: host),
          ),
        if (user != null)
          SettingAnchor(
            ids: const {'run-as'},
            radius: 0,
            child: FactRow(label: '执行身份', value: user.name ?? '未知', mono: true),
          ),
        if (shell != null)
          FactRow(
            label: agentLabel(shell.id, shell.name),
            value: shell.available ? shell.executable : '未找到',
            mono: shell.available,
            missing: !shell.available,
          ),
        SettingAnchor(
          ids: const {'backend'},
          radius: 0,
          child: FactRow(label: '执行内核', value: backend.length > 8 ? backend.substring(0, 8) : backend, mono: true),
        ),
      ],
    );
    if (!showPrices) return machineSection;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        machineSection,
        SettingAnchor(
          ids: const {'model-prices'},
          child: _MachineModelPricesSection(key: ValueKey(controller.viewed), api: controller.scopedApi),
        ),
      ],
    );
  }
}

/// 內嵌在「设置 → 执行机器」的模型價格管理區塊：依所選伺服器的 `scopedApi` 讀取與更新 `/prices`。
class _MachineModelPricesSection extends StatefulWidget {
  const _MachineModelPricesSection({super.key, required this.api});

  final Api api;

  @override
  State<_MachineModelPricesSection> createState() => _MachineModelPricesSectionState();
}

class _MachineModelPricesSectionState extends State<_MachineModelPricesSection> {
  PriceStatus? _status;
  String? _readError;
  var _supported = true;
  var _epoch = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant _MachineModelPricesSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.api != widget.api) {
      unawaited(_load());
    }
  }

  Future<void> _load() async {
    final epoch = ++_epoch;
    setState(() {
      _supported = true;
      _readError = null;
      _status = null;
    });
    try {
      final json = await widget.api.get<Map<String, dynamic>>('/prices');
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _supported = true;
        _readError = null;
        _status = PriceStatus.fromJson(json);
      });
    } on ApiError catch (error) {
      if (!mounted || epoch != _epoch) return;
      if (error.status == 404) {
        setState(() => _supported = false);
      } else {
        setState(() {
          _supported = true;
          _readError = error.message;
        });
      }
    } catch (error) {
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _supported = true;
        _readError = '$error';
      });
    }
  }

  void _onUpdated(int epoch, Map<String, dynamic> json) {
    if (!mounted || epoch != _epoch) return;
    setState(() {
      _supported = true;
      _readError = null;
      _status = PriceStatus.fromJson(json);
    });
  }

  @override
  Widget build(BuildContext context) {
    if (!_supported) return const SizedBox.shrink();
    final epoch = _epoch;
    return Padding(
      padding: EdgeInsets.only(top: 22 * cssPx(context)),
      child: UsageModelPrices(
        api: widget.api,
        status: _status,
        readError: _readError,
        settingsStyle: true,
        onChanged: (json) => _onUpdated(epoch, json),
        onConfigChanged: (json) => _onUpdated(epoch, json),
      ),
    );
  }
}
