// Claude Code 的權限規則（settings.json 的 `permissions`）：允許、詢問、拒絕三種規則與額外能讀寫的目錄，幾處規則合起來的
// 摘要（管理會話的「权限」）。對應 web/src/cli/claude/permissions.ts；測試在 test/logic/claude_permissions_test.dart（搬自
// web/src/agentNative.test.ts 的「權限規則」與 sessionManage.test.ts 的「權限那一列」）。
import '../logic/agent_native.dart';

/// 權限規則的三種：允許（不問直接做）、詢問（每次都先問）、拒絕（不讓做）。
enum RuleKind { allow, ask, deny }

const ruleKinds = <({RuleKind id, String label, String hint})>[
  (id: RuleKind.allow, label: '允许', hint: '无需询问即可执行'),
  (id: RuleKind.ask, label: '询问', hint: '每次执行前询问'),
  (id: RuleKind.deny, label: '拒绝', hint: '禁止执行'),
];

List<String> _listAt(JsonObject settings, List<String> path) {
  final value = getPath(settings, path);
  return value is List
      ? [
          for (final item in value)
            if (item is String) item,
        ]
      : [];
}

/// settings.json 裡某一種權限規則（`permissions.allow` 這些）。
List<String> rulesOf(JsonObject settings, RuleKind kind) => _listAt(settings, ['permissions', kind.name]);

/// 額外能讀寫的目錄（`permissions.additionalDirectories`）。
List<String> directoriesOf(JsonObject settings) => _listAt(settings, ['permissions', 'additionalDirectories']);

JsonObject _withList(JsonObject settings, List<String> path, List<String> list) =>
    setPath(settings, path, list.isEmpty ? null : list);

/// 加一條規則：同一條在另外兩種裡就拿掉（同時寫在允許與拒絕裡，Claude Code 照拒絕）。
JsonObject withRule(JsonObject settings, RuleKind kind, String rule) {
  final text = rule.trim();
  if (text.isEmpty) return settings;
  var next = settings;
  for (final other in ruleKinds) {
    if (other.id == kind) continue;
    next = _withList(
      next,
      ['permissions', other.id.name],
      [
        for (final item in rulesOf(next, other.id))
          if (item != text) item,
      ],
    );
  }
  final list = rulesOf(next, kind);
  return list.contains(text) ? next : _withList(next, ['permissions', kind.name], [...list, text]);
}

/// 拿掉一條規則（空了的清單與 permissions 也拿掉）。
JsonObject withoutRule(JsonObject settings, RuleKind kind, String rule) => _withList(
  settings,
  ['permissions', kind.name],
  [
    for (final item in rulesOf(settings, kind))
      if (item != rule) item,
  ],
);

/// 拿掉一個額外的目錄。
JsonObject withoutDirectory(JsonObject settings, String directory) => _withList(
  settings,
  ['permissions', 'additionalDirectories'],
  [
    for (final item in directoriesOf(settings))
      if (item != directory) item,
  ],
);

/// 加一個額外的目錄。
JsonObject withDirectory(JsonObject settings, String directory) {
  final text = directory.trim();
  final list = directoriesOf(settings);
  return text.isEmpty || list.contains(text)
      ? settings
      : _withList(settings, ['permissions', 'additionalDirectories'], [...list, text]);
}

/// 幾種權限規則各有幾條（沒有的不寫）。
String ruleCounts(JsonObject settings) => [
  for (final kind in ruleKinds)
    if (rulesOf(settings, kind.id).isNotEmpty) '${kind.label} ${rulesOf(settings, kind.id).length}',
].join(' · ');

/// 一個設定檔裡的權限規則一共幾條（允許、詢問、拒絕）。
int ruleTotal(JsonObject? settings) {
  if (settings == null) return 0;
  return ruleKinds.fold(0, (sum, kind) => sum + rulesOf(settings, kind.id).length);
}

/// 專案裡的一個 Claude Code 設定檔讀到哪了：還在讀、讀不到的原因、讀不懂（格式不對）時 json 是 null。
typedef RulesSource = ({bool loading, String? error, JsonObject? json});

/// 總覽「权限」那一列：本會話允許了幾條、這個專案（只給自己的與共享的加起來）有幾條；都沒有就是只照全局的。專案的設定
/// 檔讀不懂時照實寫（標成要注意）。
({String text, bool warn}) permissionsSummary(int granted, RulesSource local, RulesSource project) {
  if (local.loading || project.loading) return (text: '正在读取…', warn: false);
  final problems = [
    for (final (source, name) in [(local, 'settings.local.json'), (project, 'settings.json')])
      if ((source.error ?? '').isNotEmpty) source.error! else if (source.json == null) '$name 格式有误',
  ];
  if (problems.isNotEmpty) return (text: problems.join(' · '), warn: true);
  final rules = ruleTotal(local.json) + ruleTotal(project.json);
  final parts = [if (granted > 0) '本会话允许 $granted 条', if (rules > 0) '本项目 $rules 条'];
  return (text: parts.isEmpty ? '只照全局的规则' : parts.join(' · '), warn: false);
}
