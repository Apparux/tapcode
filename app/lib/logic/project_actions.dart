// 專案動作（專案根目錄 tap-code.json 的 `actions`）：一項一個常用命令（開發、測試、檢查），點了在會話旁的終端運行
// （終端的名稱就是動作的名稱）。搬自 web/src/projectActions.ts 的 actionsOf、actionShell，web/src/shells.ts 的
// ordinal、shellsOf，與 web/src/agentNative.ts 的 parseSettings；測試在 test/logic/project_actions_test.dart（搬自
// web/src/projectActions.test.ts）。編輯動作的頁面（lib/pages/actions_sheet.dart）用的 withActions、nameProblem、
// commandProblem、putAction、moved 也在這裡。
import 'dart:convert';

import '../api/models.dart' show Session;
import 'stable_sort.dart';

/// 動作的圖示（ACTION_ICONS：名稱照網頁端的字串）。
enum ActionIcon { play, test, check, build, deploy, terminal }

/// 一個動作。
typedef ProjectAction = ({String name, String command, ActionIcon icon});

/// 一個專案最多幾個動作（`ACTION_LIMIT`）。
const actionLimit = 12;

/// tap-code.json 的內容：空的當成 `{}`，不是物件或格式有誤時是 null。
Map<String, Object?>? parseSettings(String text) {
  if (text.trim().isEmpty) return {};
  try {
    final value = jsonDecode(text);
    return value is Map<String, Object?> ? value : null;
  } on FormatException {
    return null;
  }
}

/// tap-code.json 裡的動作：名稱、命令都有的才算（去掉頭尾空白），同名的只留第一個，最多 [actionLimit] 個；圖示不認得的
/// 當成「运行」。
List<ProjectAction> actionsOf(Map<String, Object?>? settings) {
  final list = settings?['actions'];
  if (list is! List) return const [];
  final seen = <String>{};
  final actions = <ProjectAction>[];
  for (final item in list) {
    if (item is! Map) continue;
    final name = item['name'] is String ? (item['name'] as String).trim() : '';
    final command = item['command'] is String ? (item['command'] as String).trim() : '';
    if (name.isEmpty || command.isEmpty || !seen.add(name)) continue;
    final icon = ActionIcon.values.where((value) => value.name == item['icon']).firstOrNull ?? ActionIcon.play;
    actions.add((name: name, command: command, icon: icon));
    if (actions.length >= actionLimit) break;
  }
  return actions;
}

/// 有效的動作名稱（[actionsOf] 的名稱）。
List<String> actionNames(Map<String, Object?>? settings) => [for (final action in actionsOf(settings)) action.name];

/// 「项目动作」那一列右邊的字（StatusMore.tsx 的 ActionsRow）：幾個、尚未添加、格式有误。
String actionsValue(String content) {
  final settings = parseSettings(content);
  if (settings == null) return '格式有误';
  final count = actionsOf(settings).length;
  return count > 0 ? '$count 个' : '尚未添加';
}

/// 這個動作在哪個終端（會話底下名稱跟動作一樣的那一個）；沒有時是 null。
Session? actionShell(Iterable<Session> shells, ProjectAction action) =>
    shells.where((shell) => shell.title == action.name).firstOrNull;

/// 動作的圖示選單上的說法（ACTION_ICONS 的第二欄）。
const actionIconLabels = {
  ActionIcon.play: '运行',
  ActionIcon.test: '测试',
  ActionIcon.check: '检查',
  ActionIcon.build: '构建',
  ActionIcon.deploy: '部署',
  ActionIcon.terminal: '终端',
};

/// 名稱、命令最多幾個字（後端的終端名稱最多 40 字）。
const nameChars = 24;
const commandChars = 2000;

/// 換掉 tap-code.json 的動作，其他的鍵照舊；圖示是預設的「运行」時不寫。
Map<String, Object?> withActions(Map<String, Object?>? settings, List<ProjectAction> actions) => {
  ...?settings,
  'actions': [
    for (final action in actions)
      action.icon == ActionIcon.play
          ? {'name': action.name, 'command': action.command}
          : {'name': action.name, 'command': action.command, 'icon': action.icon.name},
  ],
};

final _control = RegExp('[\u0000-\u001f]');
final _terminalName = RegExp(r'^终端 \d+$');

/// 名稱有什麼不對（沒有不對時是 null）：空的、太長、有換行、跟別的動作同名，或寫成「终端 2」（那是一般終端的名稱）。
/// [except] 是正在改的那一個（跟自己同名不算）。
String? nameProblem(String name, List<ProjectAction> actions, [int? except]) {
  final text = name.trim();
  if (text.isEmpty) return '请输入名称';
  if (text.runes.length > nameChars) return '名称不能超过 $nameChars 个字符';
  if (_control.hasMatch(text)) return '名称不能包含换行';
  if (_terminalName.hasMatch(text)) return '「终端 N」为普通终端的保留名称，请使用其他名称';
  for (final (index, action) in actions.indexed) {
    if (index != except && action.name == text) return '已存在同名动作';
  }
  return null;
}

/// 命令有什麼不對：空的、太長、有換行（只能一行）。
String? commandProblem(String command) {
  final text = command.trim();
  if (text.isEmpty) return '请输入命令';
  if (text.length > commandChars) return '命令不能超过 $commandChars 个字符';
  if (_control.hasMatch(text)) return '命令不能包含换行';
  return null;
}

/// 存一個動作：換掉清單裡名為 [previous] 的那一個（這一頁上一次存進去的名稱）；新的動作（[previous] 是 null）或找不到時
/// 加在最後。照名稱找、不照索引：存檔排著隊（一次存一個），後一項套在前一項存好的內容上，那時新的動作已經加進去、順序也
/// 可能變了；照索引改會改到別的動作，新的動作也會被重複加入（同名動作覆蓋原項）。
List<ProjectAction> putAction(List<ProjectAction> list, ProjectAction action, String? previous) {
  final at = previous == null ? -1 : list.indexWhere((item) => item.name == previous);
  return at < 0 ? [...list, action] : [for (final (index, item) in list.indexed) index == at ? action : item];
}

/// 移動一項（上移、下移）；移不動時傳回原清單。
List<T> moved<T>(List<T> list, int index, int step) {
  final target = index + step;
  if (index < 0 || index >= list.length || target < 0 || target >= list.length) return [...list];
  final next = [...list];
  final item = next[index];
  next[index] = next[target];
  next[target] = item;
  return next;
}

/// 後端取的名稱是「终端 N」：依號碼排，重新打開的沿用原來的號碼與位置（shells.ts 的 ordinal）；動作的終端排在最後。
int _ordinal(String title) {
  final match = RegExp(r'^终端 (\d+)$').firstMatch(title);
  // 網頁端是 Number.MAX_SAFE_INTEGER：直接寫出常數（避免網頁版 32 位元位移截斷）；號碼長得超出整數時
  // 也排在最後。
  return (match == null ? null : int.tryParse(match.group(1)!)) ?? 9007199254740991;
}

/// 某個會話的附屬終端，依號碼排（號碼相同的依建立先後）。
List<Session> shellsOf(Iterable<Session> list, String parent) {
  final shells = [
    for (final shell in list)
      if (shell.parent == parent) shell,
  ];
  shells.sortStable((a, b) {
    final order = _ordinal(a.title).compareTo(_ordinal(b.title));
    return order != 0 ? order : a.createdAt.compareTo(b.createdAt);
  });
  return shells;
}
