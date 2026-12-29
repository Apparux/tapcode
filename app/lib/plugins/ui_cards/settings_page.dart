// 「互动式卡片」插件的設定頁（設定 → 插件 → 互动式卡片）：每種 Agent 一個開關，打開後它會主動輸出卡片。開關與能不能用由
// 執行內核判斷（`/ui-cards/agents`，見 server/src/sessions/ui_cards.rs），這裡照它回的原因停用那一列。
// 舊的執行內核沒有這項能力（`capabilities.uiCardsAgents`）時，這個插件沒有設定頁（見 plugin_pages.dart）。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../logic/settings_nav.dart';
import '../../pages/settings/parts.dart';
import '../../pages/settings/settings.dart';
import '../../state/auto_save.dart';
import '../../ui/agent_pages.dart';
import '../../ui/form.dart' show cssPx;

/// 執行內核能不能設定每種 Agent 要不要主動輸出卡片。
const uiCardsCapability = 'uiCardsAgents';

/// 設定搜尋用的名稱、關鍵字與設定項。
const uiCardsPageMeta = PluginPageMeta(
  title: '互动式卡片',
  keywords: 'openui card 卡片',
  items: [SettingItem('ui-cards-agents', '让 Agent 主动输出卡片', 'claude codex antigravity agent 互动式卡片 主动 输出 openui')],
);

/// 一種 Agent 的那一列。
class UiCardAgent {
  const UiCardAgent({required this.id, required this.name, required this.enabled, this.problem, this.note});

  factory UiCardAgent.fromJson(Map<String, dynamic> json) => UiCardAgent(
    id: json['id'] as String,
    name: json['name'] as String,
    enabled: json['enabled'] == true,
    problem: json['problem'] as String?,
    note: json['note'] as String?,
  );

  final String id;
  final String name;

  /// 存著的選擇；[problem] 有值時不會生效。
  final bool enabled;

  /// 現在不能用的原因（未安装、版本不足…）。
  final String? problem;
  final String? note;
}

UiCardsScope uiCardsScopeOf(SettingsController controller) =>
    controller.extras.putIfAbsent('plugin:ui-cards', () => UiCardsScope(controller)) as UiCardsScope;

/// 設定開著時的那一份（跟著設定一起收掉）：改了就存，存好可撤銷、失敗可重試。
class UiCardsScope extends ChangeNotifier {
  UiCardsScope(this.controller);

  final SettingsController controller;

  /// 執行內核回的；還沒讀到是 null。
  List<UiCardAgent>? agents;

  /// 讀不到的原因。
  String? error;

  /// 畫面上改過、還沒存好的（或存不進去的）那幾個開關。
  Map<String, bool>? _shown;

  late final saver = ValueSaver<Map<String, bool>>(const {}, _write, onRestore: _show);

  var _asked = false;
  var _disposed = false;

  /// 每次打開這一頁都重讀：CLI 的版本與 Codex 的設定可能在別處變了。
  Future<void> load() async {
    _asked = true;
    try {
      _receive(await controller.localApi.get<List<dynamic>>('/ui-cards/agents'));
      if (!saver.saving && saver.error == null) {
        _shown = null;
        saver.saved = _stored;
      }
      error = null;
    } on Object catch (failure) {
      error = '$failure';
    }
    _changed();
  }

  void _receive(List<dynamic> body) => agents = [for (final item in body) UiCardAgent.fromJson((item as Map).cast())];

  Map<String, bool> get _stored => {for (final agent in agents ?? const <UiCardAgent>[]) agent.id: agent.enabled};

  bool isOn(UiCardAgent agent) => agent.problem == null && (_shown?[agent.id] ?? agent.enabled);

  void toggle(UiCardAgent agent, bool on) {
    final next = {..._stored, ...?_shown, agent.id: on};
    _show(next);
    unawaited(saver.save(next));
  }

  /// 只送改過的那幾個。
  Future<void> _write(Map<String, bool> next) async {
    for (final MapEntry(key: id, value: on) in next.entries) {
      if (saver.saved[id] == on) continue;
      _receive(
        await controller.localApi.put<List<dynamic>>('/ui-cards/agents/${Uri.encodeComponent(id)}', {'enabled': on}),
      );
    }
    _changed();
  }

  void _show(Map<String, bool> value) {
    _shown = value;
    _changed();
  }

  /// 摘要：哪幾種會主動輸出；都沒開時不寫，還沒讀過時先去讀（讀不到不反覆重讀，打開這一頁才再試）。
  List<String>? get summary {
    if (!_asked) unawaited(load());
    final on = [
      for (final agent in agents ?? const <UiCardAgent>[])
        if (isOn(agent)) agent.name,
    ];
    return on.isEmpty ? null : ['${on.join('、')} 主动输出'];
  }

  void _changed() {
    if (_disposed) return;
    notifyListeners();
    controller.note(() {});
  }

  @override
  void dispose() {
    _disposed = true;
    saver.dispose();
    super.dispose();
  }
}

class UiCardsSettings extends StatefulWidget {
  const UiCardsSettings({super.key});

  @override
  State<UiCardsSettings> createState() => _UiCardsSettingsState();
}

class _UiCardsSettingsState extends State<UiCardsSettings> {
  late final _scope = uiCardsScopeOf(SettingsScope.read(context));

  @override
  void initState() {
    super.initState();
    unawaited(_scope.load());
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _scope,
    builder: (context, _) {
      final agents = _scope.agents;
      if (agents == null) {
        if (_scope.error == null) return const SettingsLoading();
        return SettingsSections(children: [SettingsEmpty('读取失败：${_scope.error}')]);
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SaveStatus(doc: _scope.saver, gap: 12 * cssPx(context)),
          SettingsSection(
            title: '让以下 Agent 主动输出卡片',
            note: '对新开的会话生效，团队成员的会话除外。开启后，Agent 在方案对比、测试结果、指标与步骤清单中使用卡片',
            children: [
              for (final agent in agents)
                SettingSwitch(
                  key: ValueKey('ui-cards:${agent.id}'),
                  title: agent.name,
                  note: agent.problem ?? agent.note,
                  value: _scope.isOn(agent),
                  onChanged: agent.problem != null ? null : (on) => _scope.toggle(agent, on),
                ),
            ],
          ),
        ],
      );
    },
  );
}
