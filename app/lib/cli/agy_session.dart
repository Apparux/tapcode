// Antigravity 執行模式透過 Shift+Tab 循環切換；模型與強度帶著選好的完整標籤重新連接這個會話（啟動參數 --model）。
// 不送 agy 的 /model、/effort：它們會把選擇寫進全機共用的 settings.json，會連帶影響其他與之後開啟的會話，
// 因此改由單會話重新連接帶 --model，只作用於目前會話。
// 審批與提問卡片直接從原生終端接手，只在原生操作完成後回報。
import 'dart:async';

import '../api/models.dart' show AgentModel;
import '../logic/cli_menu.dart';
import '../logic/option_slider.dart' show OptionItem;
import '../logic/transcript.dart' show CliStatus;
import '../state/cli_menu_controller.dart' show poll;
import 'agy.dart';
import 'agy_auto_mode.dart' show AgyAutoStatus;
import 'agy_options.dart';
import 'agy_screen.dart';
import 'session.dart';

class AgySession extends CliSession {
  const AgySession();

  @override
  CliMenu? readMenu(List<String> lines) => agyMenu(lines);

  @override
  bool get monitorMenu => true;

  @override
  String? terminalNotice(List<String> lines) => agyTerminalNotice(lines);

  @override
  MenuText get menuText => agyMenuText;

  @override
  ({List<OptionItem> options, bool compact}) modes(List<String> args, String? current) =>
      (options: agySessionModes(args, current), compact: false);

  /// 帶入 Auto 可用性查詢結果的審批模式選單。
  ({List<OptionItem> options, bool compact}) modesWithAuto(
    List<String> args,
    String? current,
    AgyAutoStatus? autoStatus,
  ) => (options: agySessionModes(args, current, autoStatus), compact: false);

  /// 執行模式：按 Shift+Tab（cli.cycle_mode）直到提示列顯示目標模式；繞完一圈仍無目標（例如不支援 auto 沙箱）就停在現有模式。
  @override
  Future<void> setMode(SessionDriver driver, String target) async {
    await cycleMode(driver, target);
  }

  /// 透過 Shift+Tab 循環切換模式，傳回最終停下的模式；[quiet] 為真時不先彈出「已切换」提示，留給呼叫端複查後決定。
  Future<String?> cycleMode(SessionDriver driver, String target, {bool quiet = false}) async {
    String? read() => agyFooterMode(driver.screen());
    var current = read();
    if (current == null) {
      if (!quiet) driver.notice('现在读不到 Antigravity 的提示列，请先完成当前操作或到终端里按 Shift+Tab 切换');
      return null;
    }
    if (current == target) {
      if (!quiet) driver.remember(OptionOverride(mode: current));
      return current;
    }
    final start = current;
    for (var step = 0; step < 6 && current != target; step++) {
      await driver.keys('\x1b[Z');
      final before = current;
      final next = await poll(() {
        final mode = read();
        return mode != null && mode != before ? mode : null;
      }, const Duration(milliseconds: 1500));
      if (next == null) break;
      current = next;
      if (current == start) break;
    }
    driver.settle();
    if (!quiet) {
      driver.remember(OptionOverride(mode: current));
      if (current == target) {
        driver.flash('已切换：${agy.modeLabel(current!)}');
      } else {
        driver.notice('这个会话现在不能切到「${agy.modeLabel(target)}」，停在「${agy.modeLabel(current!)}」');
      }
    }
    return current;
  }

  /// 模型：同一個家族裡照現在的強度挑完整標籤（沒有那一檔時用清單裡的第一個），帶著它重新連接這個會話。
  /// - 清單還在讀：寫「正在读取模型列表…」，不提供 agy 自己的 /model（它會改共用的預設）。
  /// - 確定讀不到清單、或後端不支援重新連接時帶模型：才提供終端入口，並寫明會同時更改新會話的預設模型。
  @override
  ModelMenu models(SessionDriver driver, SessionNow now) {
    final listed = now.list?.models ?? const <AgentModel>[];
    final nowKey = agyFamilyKey(now.model);
    final groups = <_AgyFamilyGroup>[];
    final groupByKey = <String, _AgyFamilyGroup>{};
    for (final model in listed) {
      final rawFamily = agyModelFamily(model.name);
      final key = agyFamilyKey(model.name, resolved: model.resolved);
      final groupKey = key.isNotEmpty ? key : rawFamily;
      final existing = groupByKey[groupKey];
      if (existing != null) {
        existing.models.add(model);
      } else {
        final group = _AgyFamilyGroup(key: groupKey, defaultLabel: rawFamily, models: [model]);
        groupByKey[groupKey] = group;
        groups.add(group);
      }
    }
    _AgyFamilyGroup? activeGroup = nowKey.isEmpty ? null : groupByKey[nowKey];
    activeGroup ??= groups.where((g) => g.models.any((m) => _current(m, now))).firstOrNull;
    for (final group in groups) {
      if (identical(group, activeGroup) && _prefersDisplayFamily(now.model, group.defaultLabel)) {
        group.label = agyModelFamily(now.model);
      } else if (_latestObserved(group.models) case final observed?) {
        final observedFamily = agyModelFamily(observed.name);
        if (observedFamily.isNotEmpty) group.label = observedFamily;
      }
    }
    final title = '模型：${now.model}';
    final value = activeGroup?.label ?? agyModelFamily(now.model);
    // 伺服器資訊還沒讀到、讀取失敗：還不知道支不支援只換這個會話，不當成舊的後端，也不提供會改預設的 /model。
    if (!now.reconnectModel && now.serverLoading) {
      return ModelMenu(title: title, value: value, options: const [], note: '正在读取服务器信息…', select: (_) {});
    }
    if (!now.reconnectModel && now.serverError != null) {
      return ModelMenu(
        title: title,
        value: value,
        options: const [],
        note: '无法读取服务器信息：${now.serverError}。暂时无法切换模型，请重试。',
        retry: now.retryServer,
        select: (_) {},
      );
    }
    if (!now.reconnectModel) {
      return ModelMenu(
        title: title,
        value: value,
        options: const [],
        note: '当前服务器版本不支持仅为本会话切换模型。请更新服务器；在终端中选择模型将同时更改新会话的默认模型。',
        other: '/model',
        otherLabel: _terminalPick,
        select: (_) {},
      );
    }
    if (groups.isEmpty) {
      return ModelMenu(
        title: title,
        value: value,
        options: const [],
        note: now.listFailed ? '无法读取模型列表。在终端中选择模型将同时更改新会话的默认模型。' : '正在读取模型列表…',
        other: now.listFailed ? '/model' : null,
        otherLabel: _terminalPick,
        select: (_) {},
      );
    }
    return ModelMenu(
      title: title,
      value: value,
      options: [for (final group in groups) OptionItem(value: group.label, label: group.label)],
      select: (family) {
        final group = groups.where((g) => g.label == family).firstOrNull ?? groupByKey[agyFamilyKey(family)];
        if (group == null) return;
        if (identical(group, activeGroup)) return;
        final desiredEffort = agyLabelEffort(now.model) ?? agySlugEffort(now.model) ?? now.effort;
        final target = _pickVariantInGroup(group.models, desiredEffort, styleFrom: now.model);
        if (target == null || _current(target, now)) return;
        unawaited(driver.reconnectWith(model: target.id));
      },
    );
  }

  /// 強度寫在標籤裡：換成同一個家族那一檔的完整標籤再重新連接。清單還沒讀到、後端不支援時不列；
  /// 已讀到清單但雲端新模型尚未收錄全部檔位時，若目前模型明確帶有思考強度後綴，保底提供低／中／高切換。
  @override
  EffortMenu efforts(SessionDriver driver, SessionNow now) {
    if (!now.reconnectModel || now.list == null) {
      return EffortMenu(options: const [], select: (_) {});
    }
    final currentFamily = agyModelFamily(now.model);
    final familyKey = agyFamilyKey(now.model);
    final listed = now.list!.models;
    final familyCandidates = [
      for (final model in listed)
        if (agyModelFamily(model.name) == currentFamily ||
            (familyKey.isNotEmpty && agyFamilyKey(model.name, resolved: model.resolved) == familyKey))
          model,
    ];
    final efforts = <String>{
      for (final model in familyCandidates) ...[
        ...model.efforts.map((item) => item.id),
        ?agyLabelEffort(model.name),
        ?agySlugEffort(model.resolved),
      ],
    };
    final nowLabelEffort = agyLabelEffort(now.model);
    final nowSlugEffort = agySlugEffort(now.model);
    if (efforts.length <= 1 && (nowLabelEffort != null || nowSlugEffort != null)) {
      efforts.addAll({'low', 'medium', 'high', ?nowLabelEffort, ?nowSlugEffort});
    }
    return EffortMenu(
      options: [
        for (final entry in agyEffortLabels.entries)
          if (efforts.contains(entry.key)) OptionItem(value: entry.key, label: entry.value),
      ],
      select: (value) {
        if (!efforts.contains(value)) return;
        final currentEffort = nowLabelEffort ?? nowSlugEffort ?? now.effort;
        if (currentEffort == value) return;
        if (_latestObserved(familyCandidates) != null) {
          final target = _pickVariantInGroup(familyCandidates, value, styleFrom: now.model);
          if (target != null && !_current(target, now)) {
            unawaited(driver.reconnectWith(model: target.id));
            return;
          }
        }
        final exact = listed
            .where((model) => agyModelFamily(model.name) == currentFamily && agyLabelEffort(model.name) == value)
            .firstOrNull;
        if (exact != null) {
          if (!_current(exact, now)) unawaited(driver.reconnectWith(model: exact.id));
          return;
        }
        final canonical = familyKey.isEmpty
            ? null
            : listed
                  .where(
                    (model) =>
                        agyFamilyKey(model.name, resolved: model.resolved) == familyKey &&
                        (agyLabelEffort(model.name) == value || agySlugEffort(model.resolved) == value),
                  )
                  .firstOrNull;
        if (nowLabelEffort != null) {
          unawaited(driver.reconnectWith(model: '$currentFamily (${agyEffortCase(value)})'));
          return;
        }
        if (canonical != null) {
          final chosen = isAgyModelSlug(now.model) && (canonical.resolved?.trim().isNotEmpty ?? false)
              ? canonical.resolved!.trim()
              : canonical.id;
          if (chosen != now.model && !_current(canonical, now)) {
            unawaited(driver.reconnectWith(model: chosen));
          }
          return;
        }
        if (nowSlugEffort != null) {
          final base = now.model.trim().replaceFirst(_slugEffort, '');
          unawaited(driver.reconnectWith(model: '$base-$value'));
          return;
        }
        unawaited(driver.reconnectWith(effort: value));
      },
    );
  }

  /// 終端入口那一列：agy 自己的 /model 會把選擇寫進共用的 settings.json。
  static const _terminalPick = '在终端中选择（同时更改新会话的默认模型）…';

  bool _current(AgentModel model, SessionNow now) => model.id == now.model || model.name == now.model;

  @override
  ({OptionOverride? override, bool clearModeText, List<String> picked})? menuDone(
    String command,
    List<MenuStep> path,
  ) =>
      command == '/model' && path.isNotEmpty ? (override: null, clearModeText: false, picked: [path.last.label]) : null;

  // 原生紀錄的 model 可能是無法傳給 --model 的 slug；狀態列與明確顯示名稱才是 CLI 接受的完整名稱。
  @override
  LastSettings lastSettings({required OptionOverride override, Map<String, dynamic>? line, CliStatus? status}) =>
      LastSettings(
        model: override.model ?? _modelLabel(line, status),
        mode:
            override.mode ??
            (line?['product'] == 'antigravity' ? _cycleMode(line!['cycle_mode']) : status?.permissionMode),
        effort: override.effort ?? _effort(line) ?? status?.effort,
      );
}

/// Antigravity 思考強度選單的中文名稱。
const agyEffortLabels = <String, String>{
  'minimal': '极低',
  'low': '低',
  'medium': '中',
  'high': '高',
  'xhigh': '极高',
  'max': '最高',
};

/// 轉為 Antigravity 模型標籤括號內的強度大小寫（如 `xhigh` → `XHigh`、`minimal` → `Minimal`）。
String agyEffortCase(String effort) => switch (effort.trim().toLowerCase()) {
  'minimal' => 'Minimal',
  'low' => 'Low',
  'medium' => 'Medium',
  'high' => 'High',
  'xhigh' => 'XHigh',
  'max' => 'Max',
  final other => other.isEmpty ? '' : '${other[0].toUpperCase()}${other.substring(1)}',
};

final _labelEffort = RegExp(r'\((minimal|low|medium|high|xhigh|max)\)$', caseSensitive: false);
final _slugEffort = RegExp(r'-(extra-low|minimal|low|medium|high|xhigh|max)$', caseSensitive: false);
final _slugShape = RegExp(r'^[a-z0-9._:/-]+$');
final _omitsGemini4Prefix = RegExp(r'^gemini\s+(?!\d)', caseSensitive: false);
final _hasGemini4Prefix = RegExp(r'^gemini\s+4\s+', caseSensitive: false);

/// 判斷字串是否為小寫連字號形式的內部模型代號（而非人類可讀顯示名稱）。
bool isAgyModelSlug(String raw) {
  final trimmed = raw.trim();
  return trimmed.isNotEmpty && _slugShape.hasMatch(trimmed);
}

/// 標籤結尾的強度（「Gemini 4 Neon (High)」是 high）；不是這種寫法時是 null。
String? agyLabelEffort(String label) => _labelEffort.firstMatch(label.trim())?[1]?.toLowerCase();

/// 紀錄或 manifest `resolved` 代號結尾的強度（如 `gemini-4-carbon-medium` → `medium`、`...-extra-low` → `minimal`）。
String? agySlugEffort(String? slug) {
  if (slug == null) return null;
  final trimmed = slug.trim();
  if (trimmed.isEmpty || trimmed.contains(' ')) return null;
  final raw = _slugEffort.firstMatch(trimmed)?[1]?.toLowerCase();
  if (raw == null) return null;
  return raw == 'extra-low' ? 'minimal' : raw;
}

/// 判斷 statusLine 是否處於啟動認證過渡階段（`agent_state == 'authenticating'` 時暫時回報的是全局預設模型且無 effort）。
bool isAgyAuthenticatingStatusLine(Map<String, dynamic>? line) =>
    line?['product'] == 'antigravity' && line?['agent_state'] == 'authenticating';

class _AgyFamilyGroup {
  _AgyFamilyGroup({required this.key, required this.defaultLabel, required this.models}) : label = defaultLabel;

  final String key;
  final String defaultLabel;
  String label;
  final List<AgentModel> models;
}

bool _prefersDisplayFamily(String currentModel, String listedLabel) {
  final trimmed = currentModel.trim();
  if (trimmed.isEmpty || trimmed == '模型' || isAgyModelSlug(trimmed)) return false;
  final family = agyModelFamily(trimmed);
  if (family.isEmpty) return false;
  // 紀錄推導出的縮短名稱（如 `Opus 5.5`）不覆蓋清單中的完整名稱（`Claude Opus 5.5`）。
  if (listedLabel.toLowerCase().startsWith('claude ') && !family.toLowerCase().startsWith('claude ')) {
    return false;
  }
  return true;
}

String? _entryEffort(AgentModel model) =>
    agyLabelEffort(model.name) ??
    agySlugEffort(model.resolved) ??
    (model.efforts.length == 1 ? model.efforts.single.id : model.defaultEffort);

AgentModel? _latestObserved(List<AgentModel> candidates) {
  AgentModel? best;
  for (final model in candidates) {
    final at = model.observedAt;
    if (at == null) continue;
    if (best == null || at > best.observedAt!) {
      best = model;
    }
  }
  return best;
}

AgentModel? _pickVariantInGroup(List<AgentModel> candidates, String? effort, {String? styleFrom}) {
  if (candidates.isEmpty) return null;
  // 同一家族若有 CLI 實際回報過的 display_name，優先沿用最近回報的那種命名寫法（不拿清單舊名稱去猜）。
  final latestObserved = _latestObserved(candidates);
  if (latestObserved != null) {
    final observedFamily = agyModelFamily(latestObserved.name);
    if (effort != null) {
      final sameStyle = candidates
          .where((m) => agyModelFamily(m.name) == observedFamily && _entryEffort(m) == effort)
          .firstOrNull;
      if (sameStyle != null) return sameStyle;
      if (observedFamily.isNotEmpty && agyLabelEffort(latestObserved.name) != null) {
        final label = '$observedFamily (${agyEffortCase(effort)})';
        return AgentModel(
          id: label,
          name: label,
          efforts: latestObserved.efforts,
          defaultEffort: latestObserved.defaultEffort,
          contextWindow: latestObserved.contextWindow,
          observedAt: latestObserved.observedAt,
        );
      }
    }
    return latestObserved;
  }
  final matches = effort == null
      ? const <AgentModel>[]
      : [
          for (final model in candidates)
            if (_entryEffort(model) == effort) model,
        ];
  final pool = matches.isNotEmpty ? matches : candidates;
  if (styleFrom != null && pool.length > 1) {
    if (_omitsGemini4Prefix.hasMatch(styleFrom.trim())) {
      final preferred = pool.where((m) => _omitsGemini4Prefix.hasMatch(m.name.trim())).firstOrNull;
      if (preferred != null) return preferred;
    } else if (_hasGemini4Prefix.hasMatch(styleFrom.trim())) {
      final preferred = pool.where((m) => _hasGemini4Prefix.hasMatch(m.name.trim())).firstOrNull;
      if (preferred != null) return preferred;
    }
  }
  return pool.first;
}

/// 同一個家族裡要用的模型：強度相同的那一個，沒有時是清單裡這個家族的第一個（agy 先列高）；家族不在清單裡是 null。
AgentModel? agyLabelIn(List<AgentModel> models, String family, String? effort, {String? styleFrom}) {
  final targetKey = agyFamilyKey(family);
  final candidates = [
    for (final model in models)
      if (agyModelFamily(model.name) == family ||
          (targetKey.isNotEmpty && agyFamilyKey(model.name, resolved: model.resolved) == targetKey))
        model,
  ];
  return _pickVariantInGroup(candidates, effort, styleFrom: styleFrom);
}

String? _modelLabel(Map<String, dynamic>? line, CliStatus? status) {
  String? text(Object? value) => value is String && value.trim().isNotEmpty ? value : null;
  final validLine = line?['product'] == 'antigravity' && !isAgyAuthenticatingStatusLine(line);
  final model = validLine && line?['model'] is Map ? line!['model'] as Map : null;
  return text(model?['display_name']) ?? text(model?['id']) ?? text(status?.modelName);
}

String _cycleMode(Object? mode) => mode is String && mode.isNotEmpty ? mode : 'manual';

String? _effort(Map<String, dynamic>? line) {
  if (line?['product'] != 'antigravity' || isAgyAuthenticatingStatusLine(line)) return null;
  final topEffort = line?['effort'];
  if (topEffort is Map && topEffort['level'] is String && (topEffort['level'] as String).isNotEmpty) {
    return topEffort['level'] as String;
  }
  final model = line?['model'];
  final effort = model is Map ? model['effort'] : null;
  return effort is String && effort.isNotEmpty ? effort : null;
}
