// 設定 → Agent → 某個 CLI → 模型 頁面下方的「模型列表与公开清单」管理區塊：
// - 展示目前可用的本地模型總數、中轉快取狀態（僅非官方中轉提供手動刷新，絕不直連官方）。
// - 提供公開靜態清單（model-manifest.json）自動從 GitHub 同步開關與手動同步按鈕（不攜帶帳號憑據）。
// - 提供使用者自訂模型 ID 的新增與移除，立即同步至新會話與會話模型選單。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../api/api.dart' show ApiError;
import '../../api/models.dart' show AgentModels, AgentModelsManifest, Json;
import '../../logic/agent_files.dart' show when;
import '../../theme/theme.dart';
import '../../ui/agent_pages.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../new_draft.dart' show clearDraftCaches;
import '../team/team_member_options.dart' show clearTeamModelCaches;
import 'agent_scope.dart';

String _err(Object error) => error is ApiError ? error.message : '$error';

String _shortDate(String iso) {
  final trimmed = iso.trim();
  if (trimmed.length >= 10) return trimmed.substring(0, 10);
  return trimmed;
}

class AgentModelCatalogSection extends StatefulWidget {
  const AgentModelCatalogSection({super.key, required this.scope});

  final AgentScope scope;

  @override
  State<AgentModelCatalogSection> createState() => _AgentModelCatalogSectionState();
}

class _AgentModelCatalogSectionState extends State<AgentModelCatalogSection> {
  AgentScope get scope => widget.scope;

  final _customController = TextEditingController();
  final _customFocus = FocusNode();

  AgentModels? _catalog;
  var _loading = true;
  var _refreshing = false;
  var _clearing = false;
  var _syncingManifest = false;
  var _togglingAutoSync = false;
  var _savingCustom = false;
  String? _notice;
  String? _error;
  String? _manifestNotice;
  String? _manifestError;
  String? _customError;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _customController.dispose();
    _customFocus.dispose();
    super.dispose();
  }

  void _invalidateModelMenus() {
    clearDraftCaches();
    clearTeamModelCaches();
  }

  Future<void> _load() async {
    try {
      final json = await scope.api.get<Json>('${scope.path}/models');
      if (!mounted) return;
      setState(() {
        _catalog = AgentModels.fromJson(json);
        _loading = false;
        _error = null;
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '读取模型列表失败：${_err(error)}';
      });
    }
  }

  Future<void> _refreshCatalog() async {
    if (_refreshing) return;
    setState(() {
      _refreshing = true;
      _notice = null;
      _error = null;
    });
    try {
      final json = await scope.api.post<Json>('${scope.path}/models/refresh', const <String, dynamic>{});
      if (!mounted) return;
      _invalidateModelMenus();
      setState(() {
        _catalog = AgentModels.fromJson(json);
        _notice = json['message'] is String ? json['message'] as String : '已更新模型列表';
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() => _error = _err(error));
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  Future<void> _clearCache() async {
    if (_clearing) return;
    setState(() {
      _clearing = true;
      _notice = null;
      _error = null;
    });
    try {
      final json = await scope.api.delete<Json>('${scope.path}/models/cache');
      if (!mounted) return;
      _invalidateModelMenus();
      setState(() {
        _catalog = AgentModels.fromJson(json);
        _notice = '已清除中转模型缓存';
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() => _error = _err(error));
    } finally {
      if (mounted) setState(() => _clearing = false);
    }
  }

  Future<void> _toggleManifestAutoSync(bool on) async {
    if (_togglingAutoSync) return;
    setState(() {
      _togglingAutoSync = true;
      _manifestNotice = null;
      _manifestError = null;
    });
    try {
      await scope.api.patch<Json>('/models/manifest', {'autoSync': on});
      await _load();
      if (!mounted) return;
      setState(() => _manifestNotice = on ? '已开启公开模型清单自动同步' : '已关闭公开模型清单自动同步');
    } on Object catch (error) {
      if (!mounted) return;
      setState(() => _manifestError = _err(error));
    } finally {
      if (mounted) setState(() => _togglingAutoSync = false);
    }
  }

  Future<void> _syncManifest() async {
    if (_syncingManifest) return;
    setState(() {
      _syncingManifest = true;
      _manifestNotice = null;
      _manifestError = null;
    });
    try {
      final status = AgentModelsManifest.fromJson(
        await scope.api.post<Json>('/models/manifest/sync', const <String, dynamic>{}, const Duration(seconds: 30)),
      );
      _invalidateModelMenus();
      await _load();
      if (!mounted) return;
      setState(() {
        _manifestNotice = '已同步公开模型清单（${_shortDate(status.updatedAt)}，共 ${status.count} 项）';
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() => _manifestError = _err(error));
    } finally {
      if (mounted) setState(() => _syncingManifest = false);
    }
  }

  Future<void> _saveCustomList(List<String> next) async {
    if (_savingCustom) return;
    setState(() {
      _savingCustom = true;
      _customError = null;
    });
    try {
      final json = await scope.api.put<Json>('${scope.path}/models/custom', {'models': next});
      if (!mounted) return;
      _invalidateModelMenus();
      setState(() => _catalog = AgentModels.fromJson(json));
    } on Object catch (error) {
      if (!mounted) return;
      setState(() => _customError = _err(error));
    } finally {
      if (mounted) setState(() => _savingCustom = false);
    }
  }

  Future<void> _addCustom() async {
    final value = _customController.text.trim();
    if (value.isEmpty) {
      setState(() => _customError = '请输入模型名称');
      return;
    }
    if (value.contains('\n') || value.contains('\r')) {
      setState(() => _customError = '模型名称不能包含换行');
      return;
    }
    final existing = _catalog?.meta?.customModels ?? const <String>[];
    if (existing.contains(value)) {
      _customController.clear();
      setState(() => _customError = null);
      return;
    }
    await _saveCustomList([...existing, value]);
    if (mounted && _customError == null) {
      _customController.clear();
    }
  }

  Future<void> _removeCustom(String id) async {
    final existing = _catalog?.meta?.customModels ?? const <String>[];
    await _saveCustomList([
      for (final item in existing)
        if (item != id) item,
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final meta = _catalog?.meta;
    final manifest = meta?.manifest;
    final total = _catalog?.models.length ?? 0;
    final isRelay = meta?.isRelay ?? false;
    final endpoint = meta?.endpoint;
    final cachedCount = meta?.cachedCount ?? 0;
    final observedCount = meta?.observedCount ?? 0;
    final customModels = meta?.customModels ?? const <String>[];

    final summaryParts = <String>[
      if (_loading) '正在读取本地清单…' else '共 $total 个可用模型',
      if (!_loading && cachedCount > 0)
        '中转缓存 $cachedCount 个${meta?.updatedAt != null ? ' · 更新于 ${when(meta!.updatedAt!)}' : ''}',
      if (!_loading && observedCount > 0) '历史会话记录 $observedCount 个',
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingsSection(
          title: '模型列表来源',
          note: DocNote(
            isRelay
                ? '打开页面与菜单时仅读取本地缓存与公开清单，不自动联网。点击刷新将仅向当前中转地址（${endpoint ?? ''}）查询模型列表，不连接官方接口。'
                : '打开页面与菜单时仅读取本地文件、历史会话记录、公开清单与自定义模型，不连接官方接口，也不提供直连官方查询。',
          ),
          children: [
            Padding(
              padding: EdgeInsets.all(setX * k),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 10 * k,
                children: [
                  Text(
                    summaryParts.join(' · '),
                    style: TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w500, color: c.fg),
                  ),
                  Wrap(
                    spacing: 8 * k,
                    runSpacing: 8 * k,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      TapButton(
                        label: isRelay ? '从中转刷新模型' : '重新读取本地清单',
                        icon: TapIcon.refreshCw,
                        small: true,
                        primary: isRelay,
                        busy: _refreshing,
                        onPressed: _loading || _refreshing ? null : () => unawaited(_refreshCatalog()),
                      ),
                      if (cachedCount > 0)
                        TapTextButton(label: '清除中转缓存', onPressed: _clearing ? null : () => unawaited(_clearCache())),
                    ],
                  ),
                  if (_notice != null)
                    Semantics(
                      liveRegion: true,
                      child: Text(_notice!, style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg)),
                    ),
                  if (_error != null)
                    Semantics(
                      liveRegion: true,
                      child: Text(_error!, style: TapText.sans(11.6071, height: 17.4107, color: c.destructive)),
                    ),
                ],
              ),
            ),
          ],
        ),
        if (manifest != null) ...[
          SizedBox(height: 22 * k),
          SettingsSection(
            title: '公开模型清单',
            note: const DocNote('默认从仓库公开静态文件 model-manifest.json 拉取更新，不携带任何账号凭据，也不连接官方模型接口。关闭后仅使用内置清单与本地来源。'),
            children: [
              SettingSwitch(
                title: '从 GitHub 自动同步公开清单',
                note: manifest.synced
                    ? '已同步 · 清单日期 ${_shortDate(manifest.updatedAt)} · 来源 ${manifest.source}'
                    : '当前使用内置清单（${_shortDate(manifest.builtinUpdatedAt)}）· 来源 ${manifest.source}',
                value: manifest.autoSync,
                onChanged: _togglingAutoSync ? null : (on) => unawaited(_toggleManifestAutoSync(on)),
              ),
              Padding(
                padding: EdgeInsets.fromLTRB(setX * k, 10 * k, setX * k, setX * k),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 8 * k,
                  children: [
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TapButton(
                        label: '立即同步公开清单',
                        icon: TapIcon.download,
                        small: true,
                        busy: _syncingManifest,
                        onPressed: _syncingManifest ? null : () => unawaited(_syncManifest()),
                      ),
                    ),
                    if (_manifestNotice != null)
                      Semantics(
                        liveRegion: true,
                        child: Text(_manifestNotice!, style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg)),
                      ),
                    if (_manifestError != null)
                      Semantics(
                        liveRegion: true,
                        child: Text(
                          _manifestError!,
                          style: TapText.sans(11.6071, height: 17.4107, color: c.destructive),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ],
        SizedBox(height: 22 * k),
        SettingsSection(
          title: '自定义模型',
          note: const DocNote('手动添加的模型标识会立即出现在新会话与会话模型菜单中，无需连接官方接口。'),
          children: [
            Padding(
              padding: EdgeInsets.all(setX * k),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 10 * k,
                children: [
                  Row(
                    spacing: 8 * k,
                    children: [
                      Expanded(
                        child: Semantics(
                          label: '自定义模型名称',
                          child: FieldBox(
                            controller: _customController,
                            focus: _customFocus,
                            mono: true,
                            placeholder: '输入模型标识，例如 claude-opus-5-5',
                            onSubmitted: (_) => unawaited(_addCustom()),
                          ),
                        ),
                      ),
                      TapButton(
                        label: '添加',
                        icon: TapIcon.plus,
                        small: true,
                        busy: _savingCustom,
                        onPressed: _savingCustom ? null : () => unawaited(_addCustom()),
                      ),
                    ],
                  ),
                  if (_customError != null)
                    Semantics(
                      liveRegion: true,
                      child: Text(_customError!, style: TapText.sans(11.6071, height: 17.4107, color: c.destructive)),
                    ),
                  if (customModels.isNotEmpty)
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 6 * k,
                      children: [
                        for (final model in customModels)
                          Row(
                            spacing: 8 * k,
                            children: [
                              Expanded(
                                child: Text(
                                  model,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TapText.mono(11.6071, height: 17.4107, color: c.fg),
                                ),
                              ),
                              TapTextButton(
                                label: '移除',
                                onPressed: _savingCustom ? null : () => unawaited(_removeCustom(model)),
                              ),
                            ],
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
}
