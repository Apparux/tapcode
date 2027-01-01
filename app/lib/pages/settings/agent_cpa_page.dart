// 設定 → Agent → 某個 CLI 的「账号池额度 (CPA)」配置與即時預覽子頁。
import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/services.dart' show TextCapitalization;
import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../api/models.dart' show Json;
import '../../logic/cpa_quota.dart';
import '../../state/cpa_quota.dart';
import '../../theme/color_mix.dart' show MixSpace;
import '../../theme/theme.dart';
import '../../ui/agent_pages.dart';
import '../../ui/controls.dart';
import '../../ui/cursor_blink.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/metric_cards.dart';
import '../../ui/ui_scale.dart';
import '../session/cpa_pool_card.dart';
import 'agent_scope.dart';
import 'parts.dart' show ArmedDangerButton;

String _errText(Object error) => error is ApiError ? error.message : '$error';

class AgentCpaPage extends StatefulWidget {
  const AgentCpaPage({super.key, required this.scope});

  final AgentScope scope;

  @override
  State<AgentCpaPage> createState() => _AgentCpaPageState();
}

class _AgentCpaPageState extends State<AgentCpaPage> {
  AgentScope get scope => widget.scope;

  final _urlController = TextEditingController();
  final _keyController = TextEditingController();
  late final CpaQuotaStore _quotaStore = cpaQuotaStoreOf(scope.api, scope.id);

  var _loading = true;
  var _enabled = true;
  var _provider = '';
  var _hasKey = false;
  var _configured = false;
  var _showKey = false;

  var _saving = false;
  var _testing = false;
  var _deleting = false;
  var _confirmClear = false;
  SaveState _saveState = SaveState.idle;
  String _saveMessage = '管理密钥仅加密保存于服务端，连接与查询由后端完成';
  CpaTestResult? _testResult;
  String? _testError;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _urlController.dispose();
    _keyController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() => _loading = true);
    try {
      final json = await scope.api.get<Json>('${scope.path}/cpa');
      final cfg = CpaConfig.fromJson(json);
      scope.setCpa(cfg);
      if (!mounted) return;
      _urlController.text = cfg.url;
      _keyController.clear();
      setState(() {
        _enabled = cfg.configured ? cfg.enabled : true;
        _provider = cfg.provider;
        _hasKey = cfg.hasKey;
        _configured = cfg.configured;
        _loading = false;
      });
      if (cfg.configured && cfg.enabled) {
        unawaited(_quotaStore.load(force: true));
      }
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _saveState = SaveState.error;
        _saveMessage = '读取配置失败：${_errText(error)}';
      });
    }
  }

  Future<void> _test() async {
    if (_testing) return;
    final url = _urlController.text.trim();
    final key = _keyController.text.trim();
    if (url.isEmpty) {
      setState(() {
        _testResult = null;
        _testError = '请先填写 CPA 服务地址';
      });
      return;
    }
    if (key.isEmpty && !_hasKey) {
      setState(() {
        _testResult = null;
        _testError = '请先填写管理密钥';
      });
      return;
    }
    setState(() {
      _testing = true;
      _testResult = null;
      _testError = null;
    });
    try {
      final json = await scope.api.post<Json>('${scope.path}/cpa/test', {
        'url': url,
        'managementKey': key,
        'provider': _provider,
      }, const Duration(seconds: 20));
      final result = CpaTestResult.fromJson(json);
      if (!mounted) return;
      setState(() {
        _testResult = result;
        _testError = result.ok ? null : (result.error ?? result.message);
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _testResult = null;
        _testError = _errText(error);
      });
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  Future<void> _save() async {
    if (_saving) return;
    final url = _urlController.text.trim();
    final key = _keyController.text.trim();
    if (_enabled && url.isEmpty) {
      setState(() {
        _saveState = SaveState.error;
        _saveMessage = '保存失败：请填写 CPA 服务地址';
      });
      return;
    }
    if (_enabled && key.isEmpty && !_hasKey) {
      setState(() {
        _saveState = SaveState.error;
        _saveMessage = '保存失败：请填写管理密钥';
      });
      return;
    }
    setState(() {
      _saving = true;
      _saveState = SaveState.saving;
      _saveMessage = '正在保存…';
    });
    try {
      final json = await scope.api.put<Json>('${scope.path}/cpa', {
        'enabled': _enabled,
        'url': url,
        'managementKey': key,
        'provider': _provider,
      });
      final cfg = CpaConfig.fromJson(json);
      scope.setCpa(cfg);
      if (!mounted) return;
      _urlController.text = cfg.url;
      _keyController.clear();
      setState(() {
        _enabled = cfg.enabled;
        _provider = cfg.provider;
        _hasKey = cfg.hasKey;
        _configured = cfg.configured;
        _saveState = SaveState.ok;
        _saveMessage = '已保存';
      });
      if (cfg.configured && cfg.enabled) {
        unawaited(_quotaStore.invalidateAndReload(force: true));
      } else {
        unawaited(_quotaStore.invalidateAndReload(force: false));
      }
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _saveState = SaveState.error;
        _saveMessage = '保存失败：${_errText(error)}';
      });
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _delete() async {
    if (_deleting) return;
    setState(() {
      _deleting = true;
      _saveState = SaveState.saving;
      _saveMessage = '正在清除配置…';
    });
    try {
      await scope.api.delete<Object?>('${scope.path}/cpa');
      const cleared = CpaConfig(enabled: false, url: '', provider: '', hasKey: false);
      scope.setCpa(cleared);
      if (!mounted) return;
      _urlController.clear();
      _keyController.clear();
      setState(() {
        _enabled = true;
        _provider = '';
        _hasKey = false;
        _configured = false;
        _confirmClear = false;
        _testResult = null;
        _testError = null;
        _saveState = SaveState.ok;
        _saveMessage = '已清除配置';
      });
      unawaited(_quotaStore.invalidateAndReload(force: false));
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _saveState = SaveState.error;
        _saveMessage = '清除失败：${_errText(error)}';
      });
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        StatusLine(state: _saveState, text: _saveMessage),
        SizedBox(height: 16 * k),
        if (_loading)
          const SettingsLoading()
        else ...[
          SettingsSection(
            title: '连接设置',
            icon: TapIcon.gauge,
            note: DocNote(
              '配置 ${scope.name} 绑定的 CPA (CLIProxyAPI) 地址与管理密钥。仅通过 CPA 原生管理接口查询，不会自动轮询或随页面刷新请求 CPA；手动查询后的结果将持久保存于服务端。',
            ),
            children: [
              SettingSwitch(
                title: '启用账号池额度查询',
                note: '关闭后暂停该 Agent 的账号池查询，配置与密钥将保留',
                value: _enabled,
                onChanged: (value) => setState(() => _enabled = value),
              ),
              Padding(
                padding: EdgeInsets.all(setX * k),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 14 * k,
                  children: [
                    Field(
                      label: 'CPA 服务地址',
                      hint: '支持 http(s)://host:port，自动去除末尾 /v1',
                      child: _InputBox(
                        controller: _urlController,
                        label: 'CPA 服务地址',
                        placeholder: 'http://127.0.0.1:8317',
                      ),
                    ),
                    Field(
                      label: '管理密钥 (Management Key)',
                      hint: _hasKey ? '已保存管理密钥；留空表示沿用现有密钥，输入新值将覆盖' : 'CPA 管理接口 Bearer 密钥，仅加密保存于服务端',
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        spacing: 6 * k,
                        children: [
                          if (_hasKey)
                            const Align(
                              alignment: Alignment.centerLeft,
                              child: MetricPill(
                                text: '已配置管理密钥',
                                tone: MetricTone.success,
                                icon: TapIcon.circleCheck,
                                compact: true,
                              ),
                            ),
                          _InputBox(
                            controller: _keyController,
                            label: '管理密钥',
                            placeholder: _hasKey ? '留空沿用已保存的密钥' : '请输入管理密钥',
                            obscure: !_showKey,
                            trailing: TouchHitPad(
                              minWidth: 38,
                              minHeight: 38,
                              child: FocusTap(
                                onTap: () => setState(() => _showKey = !_showKey),
                                radius: TapSizes.radiusSm * k,
                                unit: k,
                                child: Semantics(
                                  container: true,
                                  button: true,
                                  label: _showKey ? '隐藏管理密钥' : '显示管理密钥',
                                  excludeSemantics: true,
                                  onTap: () => setState(() => _showKey = !_showKey),
                                  child: GestureDetector(
                                    behavior: HitTestBehavior.opaque,
                                    onTap: () => setState(() => _showKey = !_showKey),
                                    child: Padding(
                                      padding: EdgeInsets.all(4 * k),
                                      child: TapIconView(
                                        _showKey ? TapIcon.eyeOff : TapIcon.eye,
                                        size: 14 * k,
                                        color: c.mutedFg,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    Field(
                      label: '供应商品类筛选',
                      hint: '可选：仅展示特定供应商的账号池；选「全部供应商」则聚合全部账号',
                      child: Wrap(
                        spacing: 6 * k,
                        runSpacing: 6 * k,
                        children: [
                          for (final (value, label) in cpaProviderOptions)
                            _ProviderChip(
                              label: label,
                              selected: _provider == value,
                              onTap: () => setState(() => _provider = value),
                            ),
                        ],
                      ),
                    ),
                    if (_testResult != null || _testError != null) _TestBanner(result: _testResult, error: _testError),
                    Wrap(
                      spacing: 8 * k,
                      runSpacing: 8 * k,
                      children: [
                        TapButton(
                          label: '保存',
                          primary: true,
                          small: true,
                          busy: _saving,
                          onPressed: _saving || _deleting ? null : _save,
                        ),
                        TapButton(
                          label: '测试连接',
                          icon: TapIcon.flaskConical,
                          small: true,
                          busy: _testing,
                          onPressed: _testing || _saving || _deleting ? null : _test,
                        ),
                        if (_configured && !_confirmClear)
                          TapButton(
                            label: '清除配置',
                            icon: TapIcon.trash2,
                            small: true,
                            quietDanger: true,
                            busy: _deleting,
                            onPressed: _deleting || _saving ? null : () => setState(() => _confirmClear = true),
                          ),
                      ],
                    ),
                    if (_configured && _confirmClear)
                      Container(
                        padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 10 * k),
                        decoration: BoxDecoration(
                          color: mix(c.destructive, 0.06, c.bg),
                          border: Border.all(color: mix(c.destructive, 0.35, c.border), width: k),
                          borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          spacing: 8 * k,
                          children: [
                            Text(
                              '确认清除 CPA 配置与已保存的管理密钥？清除后需重新填写方可恢复账号池额度查询。',
                              style: TapText.sans(11.6071, height: 17.5, color: c.fg),
                            ),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.end,
                              spacing: 8 * k,
                              children: [
                                TapButton(
                                  label: '取消',
                                  small: true,
                                  onPressed: _deleting ? null : () => setState(() => _confirmClear = false),
                                ),
                                ArmedDangerButton(label: '确认清除', onPressed: _deleting || _saving ? null : _delete),
                              ],
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
          if (_configured && _enabled) ...[SizedBox(height: 18 * k), CpaPoolCard(store: _quotaStore, title: '账号池额度')],
        ],
      ],
    );
  }
}

class _InputBox extends StatefulWidget {
  const _InputBox({
    required this.controller,
    required this.label,
    required this.placeholder,
    this.obscure = false,
    this.trailing,
  });

  final TextEditingController controller;
  final String label;
  final String placeholder;
  final bool obscure;
  final Widget? trailing;

  @override
  State<_InputBox> createState() => _InputBoxState();
}

class _InputBoxState extends State<_InputBox> {
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    _focus.addListener(() {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final focused = _focus.hasFocus;
    return Semantics(
      label: widget.label,
      textField: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _focus.requestFocus,
        child: AnimatedContainer(
          duration: TapMotion.fast,
          constraints: BoxConstraints(minHeight: 36 * k),
          padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 6 * k),
          decoration: BoxDecoration(
            color: c.bg,
            borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            border: Border.all(color: focused ? c.brand.withValues(alpha: 0.45) : c.border, width: k),
            boxShadow: [if (focused) BoxShadow(color: c.brand.withValues(alpha: 0.12), spreadRadius: 3 * k)],
          ),
          child: Row(
            spacing: 6 * k,
            children: [
              Expanded(
                child: CupertinoTextField(
                  cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
                  controller: widget.controller,
                  focusNode: _focus,
                  obscureText: widget.obscure,
                  decoration: null,
                  padding: EdgeInsets.zero,
                  style: TapText.mono(12.5357, height: 18.5, color: c.fg),
                  placeholder: widget.placeholder,
                  placeholderStyle: TapText.mono(12.5357, height: 18.5, color: c.mutedFg),
                  cursorColor: c.brand,
                  autocorrect: false,
                  enableSuggestions: false,
                  textCapitalization: TextCapitalization.none,
                ),
              ),
              ?widget.trailing,
            ],
          ),
        ),
      ),
    );
  }
}

class _ProviderChip extends StatelessWidget {
  const _ProviderChip({required this.label, required this.selected, required this.onTap});

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    return FocusTap(
      onTap: onTap,
      radius: TapSizes.radiusPill,
      unit: k,
      child: Semantics(
        button: true,
        toggled: selected,
        label: label,
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Container(
            constraints: BoxConstraints(minHeight: touch ? 34.0 : 28 * k),
            padding: EdgeInsets.symmetric(horizontal: 11 * k, vertical: touch ? 8.0 : 5 * k),
            decoration: BoxDecoration(
              color: selected ? c.brandSoft : c.bg,
              border: Border.all(color: selected ? c.brand.withValues(alpha: 0.5) : c.border, width: k),
              borderRadius: BorderRadius.circular(TapSizes.radiusPill),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text(
                  label,
                  style: TapText.sans(
                    11.1429,
                    height: 15.5,
                    weight: selected ? FontWeight.w600 : FontWeight.w400,
                    color: selected ? c.brand : c.fg2,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _TestBanner extends StatelessWidget {
  const _TestBanner({this.result, this.error});

  final CpaTestResult? result;
  final String? error;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final dark = theme.dark;
    final k = cssPx(context);
    final ok = result != null && result!.ok && error == null;
    final tone = ok ? c.success : c.destructive;
    final bg = mix(tone, dark ? 0.18 : 0.10, c.surface, space: MixSpace.oklab);
    final fg = mix(tone, dark ? 0.85 : 0.78, c.fg, space: MixSpace.oklab);
    final String text;
    if (ok) {
      final res = result!;
      final details = <String>[
        if (res.apiVersion != null && res.apiVersion!.isNotEmpty) res.apiVersion!,
        '共 ${res.totalAccounts} 个账号',
        if (res.matchedAccounts != res.totalAccounts) '当前筛选匹配 ${res.matchedAccounts} 个',
      ];
      text = '${res.message}（${details.join('，')}）';
    } else {
      final reason = (error ?? result?.error ?? result?.message ?? '').trim();
      text = reason.isNotEmpty ? reason : '连接测试失败';
    }
    return Semantics(
      liveRegion: true,
      child: Container(
        padding: EdgeInsets.symmetric(horizontal: 10 * k, vertical: 7 * k),
        decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(TapSizes.radiusSm * k)),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 6 * k,
          children: [
            Padding(
              padding: EdgeInsets.only(top: 1.5 * k),
              child: TapIconView(ok ? TapIcon.circleCheck : TapIcon.circleAlert, size: 13 * k, color: fg),
            ),
            Expanded(
              child: Text(text, style: TapText.sans(11.1429, height: 16, color: fg)),
            ),
          ],
        ),
      ),
    );
  }
}
